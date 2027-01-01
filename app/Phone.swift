import AVFoundation
import CryptoKit
import Foundation
import Network

struct CallError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

let callFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
let playFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SamsungCalls.log")
private let logQueue = DispatchQueue(label: "log")
private let logHandle: FileHandle? = {
    FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
    return FileHandle(forWritingAtPath: logURL.path)
}()

/// Keeps status messages from the latest run, with phone numbers masked.
func log(_ message: String) {
    let masked = message.replacingOccurrences(of: "\\+?[0-9]{7,}", with: "<number>", options: .regularExpression)
    let line = "[\(Date().formatted(date: .omitted, time: .standard))] \(masked)\n"
    logQueue.async { logHandle?.write(Data(line.utf8)) }
}

/// Android Studio's adb, or Homebrew's. Looked up each time, so installing it does not need a restart.
private func findAdb() -> String? {
    [FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}
private let phoneJar = "/data/local/tmp/samsung-calls-app.jar"

@discardableResult
private func runAdb(_ arguments: [String], limit: Double = 20, input: Data? = nil) throws -> String {
    guard let adb = findAdb() else { throw CallError(message: "adb is not installed. See the README") }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: adb)
    process.arguments = arguments
    let inputPipe = Pipe()
    process.standardInput = input == nil ? FileHandle.nullDevice : inputPipe
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    if let input {
        inputPipe.fileHandleForWriting.write(input)
        try? inputPipe.fileHandleForWriting.close()
    }
    // adb can hang for over a minute on an address the phone no longer has.
    DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
        if process.isRunning { process.terminate() }
    }
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    if process.terminationStatus != 0 { throw CallError(message: "adb: \(output)") }
    return output.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// One connection to the phone. The helper there keeps running, so usually this only has to reach it:
/// over the private link, or through adb to start the helper or when the private link is unavailable.
final class PhoneSession {
    let link: PhoneLink
    let isPrivate: Bool
    /// Removes adb's port when the session ends.
    private let cleanUp: () -> Void

    /// Blocks while connecting, so call it off the main thread.
    /// - Parameters:
    ///   - privateLinks: what the network currently announces for the private link.
    ///   - debugging: what it announces for Wireless debugging.
    init(jar: String, home: String?, privateLinks: PhoneWatcher, debugging debuggingServices: PhoneWatcher) throws {
        // Named after its contents, so an updated app does not talk to an outdated helper.
        let digest = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: jar)))
        let version = "samsung-calls-" + digest.prefix(4).map { String(format: "%02x", $0) }.joined()

        if home != nil, let pairing = Pairing.load(), let (link, running) = Self.reachPrivately(pairing, announced: privateLinks.services(named: pairing.name)) {
            if running == version {
                self.link = link
                isPrivate = true
                cleanUp = {}
                return
            }
            log("The helper needs updating")
            link.send("C", Data("debugging on".utf8))
            Thread.sleep(forTimeInterval: 4)
            link.disconnect()
        }

        let serial = try Self.findPhone(search: !debuggingServices.isEmpty)
        guard let port = UInt16(try runAdb(["-s", serial, "forward", "tcp:0", "localabstract:\(version)"])) else {
            throw CallError(message: "adb gave no port")
        }
        let removePort = { _ = try? runAdb(["-s", serial, "forward", "--remove", "tcp:\(port)"]) }
        do {
            let debugging: PhoneLink
            if Pairing.load() != nil, let running = Self.reach(port) {
                debugging = running
            } else {
                try Self.startHelper(serial: serial, jar: jar, version: version)
                debugging = try Self.waitForHelper(port)
                log("Helper started")
            }
            if let home, let direct = Self.switchToPrivate(from: debugging, serial: serial, home: home) {
                removePort()
                link = direct
                isPrivate = true
                cleanUp = {}
            } else {
                link = debugging
                isPrivate = false
                cleanUp = removePort
            }
        } catch {
            removePort()
            throw error
        }
    }

    /// Tries everything announced under the phone's name, then the last address that worked.
    private static func reachPrivately(_ pairing: Pairing, announced: [NWEndpoint]) -> (PhoneLink, String)? {
        func greeted(_ link: PrivateLink?) -> (PhoneLink, String)? {
            guard let link else { return nil }
            guard let version = link.greeting() else {
                link.disconnect()
                return nil
            }
            if let address = link.address, address != pairing.address {
                var updated = pairing
                updated.address = address
                try? updated.save()
            }
            return (link, version)
        }
        for endpoint in announced {
            if let found = greeted(try? PrivateLink(endpoint: endpoint, pairing: pairing)) { return found }
        }
        return pairing.address.flatMap { greeted(try? PrivateLink(address: $0, pairing: pairing)) }
    }

    /// The helper offers the private link only after hearing which network is home.
    private static func switchToPrivate(from debugging: PhoneLink, serial: String, home: String) -> PhoneLink? {
        guard var pairing = Pairing.load() else { return nil }
        debugging.send("C", Data("home \(home)".utf8))
        for _ in 0..<4 {
            Thread.sleep(forTimeInterval: 1)
            debugging.send("C", Data("ping".utf8))
            let route = (try? runAdb(["-s", serial, "shell", "ip -4 addr show wlan0"])) ?? ""
            guard let range = route.range(of: "(?<=inet )[0-9.]+", options: .regularExpression) else { continue }
            pairing.address = String(route[range])
            guard let link = try? PrivateLink(address: pairing.address!, pairing: pairing) else { continue }
            if link.greeting() != nil {
                try? pairing.save()
                return link
            }
            link.disconnect()
        }
        log("Private link unavailable, staying on Wireless debugging")
        return nil
    }

    private static func reach(_ port: UInt16) -> PhoneLink? {
        guard let link = try? DebuggingLink(port: port) else { return nil }
        // adb accepts connections even when nothing is listening on the phone.
        if link.greeting() != nil { return link }
        link.disconnect()
        return nil
    }

    private static func startHelper(serial: String, jar: String, version: String) throws {
        // Ends other versions, and keeps the last log to show why a helper stopped. The brackets stop the pattern from matching this command itself.
        _ = try? runAdb(["-s", serial, "shell", "pkill -f '[C]allServer'; cd /data/local/tmp && mv samsung-calls-helper.log samsung-calls-helper.old.log"])
        try runAdb(["-s", serial, "push", jar, phoneJar])
        let (pairing, phoneFile) = try Pairing.make()
        let path = "/data/local/tmp/samsung-calls.pairing"
        // Created readable by the shell user only. The helper deletes it as soon as it has read it.
        try runAdb(["-s", serial, "shell", "-T", "umask 077; rm -f \(path); cat > \(path)"], input: phoneFile)
        // setsid detaches it, so it outlives this connection and Wireless debugging.
        try runAdb(["-s", serial, "shell", "CLASSPATH=\(phoneJar) setsid nohup app_process / CallServer \(version) \(path)"
            + " </dev/null >/data/local/tmp/samsung-calls-helper.log 2>&1 &"])
        try pairing.save()
    }

    private static func waitForHelper(_ port: UInt16) throws -> PhoneLink {
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.4)
            if let link = reach(port) { return link }
        }
        throw CallError(message: "The phone helper did not start")
    }

    private static func findPhone(search: Bool) throws -> String {
        if let phone = try readyPhone() { return phone }
        let missing = CallError(message: "Phone not found. Check it is on your home Wi-Fi. If it restarted, turn on Wireless debugging")
        guard search else { throw missing }
        // adb refuses computers the phone has not already trusted, so trying each address is safe.
        for address in PhoneFinder.debuggingAddresses() {
            _ = try? runAdb(["connect", address], limit: 5)
        }
        if let phone = try readyPhone() { return phone }
        throw missing
    }

    private static func readyPhone() throws -> String? {
        let lines = try runAdb(["devices"]).split(separator: "\n").dropFirst()
        if lines.contains(where: { $0.hasSuffix("\tunauthorized") }) { throw CallError(message: "Allow debugging on your phone") }
        let ready = lines.filter { $0.hasSuffix("\tdevice") }.compactMap { $0.split(separator: "\t").first.map(String.init) }
        return ready.first { $0.contains("_adb-tls") || $0.contains(":") } ?? ready.first
    }

    func command(_ text: String) {
        link.send("C", Data(text.utf8))
    }

    func close() {
        link.disconnect()
        cleanUp()
    }
}
