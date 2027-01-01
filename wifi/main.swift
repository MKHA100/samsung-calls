import AVFoundation
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

/// Output of the latest run, with phone numbers masked.
let logFile: FileHandle? = {
    let path = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        .deletingLastPathComponent().appendingPathComponent("build/last-run.log").path
    FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
    return FileHandle(forWritingAtPath: path)
}()
let logQueue = DispatchQueue(label: "log")

func log(_ message: String) {
    let line = "[\(Date().formatted(date: .omitted, time: .standard))] \(message)"
    logQueue.sync {
        print(line)
        let masked = line.replacingOccurrences(of: "\\+?[0-9]{7,}", with: "<number>", options: .regularExpression)
        logFile?.write(Data((masked + "\n").utf8))
    }
}

func fail(_ message: String) -> Never {
    log("ERROR: \(message)")
    exit(1)
}

let adb = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Android/sdk/platform-tools/adb"
let jar = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    .deletingLastPathComponent().appendingPathComponent("build/server.jar").path
let phoneJar = "/data/local/tmp/samsung-calls.jar"
let callFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
let playFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!

func runAdb(_ arguments: [String]) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: adb)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { fail("cannot run adb: \(error)") }
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    if process.terminationStatus != 0 { fail("adb \(arguments[0]): \(output)") }
    return output.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The framed connection to the phone, through adb.
final class PhoneLink {
    private let socket: Int32
    private let queue = DispatchQueue(label: "phone-send")

    init(port: UInt16) {
        socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 { fail("cannot reach the phone server") }
        var on: Int32 = 1
        setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    func send(_ type: Character, _ payload: Data) {
        var frame = Data([type.asciiValue!])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        queue.async { [socket] in
            frame.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = write(socket, bytes.baseAddress! + sent, bytes.count - sent)
                    if count <= 0 { return }
                    sent += count
                }
            }
        }
    }

    private func read(_ count: Int) -> Data? {
        var data = Data(count: count)
        var received = 0
        while received < count {
            let n = data.withUnsafeMutableBytes { recv(socket, $0.baseAddress! + received, count - received, 0) }
            if n <= 0 { return nil }
            received += n
        }
        return data
    }

    func receive(_ handle: (Character, Data) -> Void) {
        while let header = read(5) {
            let length = header.dropFirst().reduce(0) { $0 << 8 | Int($1) }
            guard length <= 65536, let payload = length == 0 ? Data() : read(length) else { return }
            handle(Character(UnicodeScalar(header[0])), payload)
        }
    }
}

/// Plays the caller and captures the Mac mic, only while a call is active.
final class CallAudio {
    private let link: PhoneLink?
    private let echoCancel: Bool
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private let lock = NSLock()
    private var queued = 0
    private var micPeak: Int32 = 0
    private var micFrames = 0

    init(link: PhoneLink?, echoCancel: Bool) {
        self.link = link
        self.echoCancel = echoCancel
    }

    func start() {
        stop()
        if echoCancel, startEngine(echoCancel: true) { return }
        if !startEngine(echoCancel: false) { log("No Mac audio: you will not hear the caller and they will not hear you") }
    }

    private func startEngine(echoCancel: Bool) -> Bool {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        do {
            if echoCancel { try engine.inputNode.setVoiceProcessingEnabled(true) }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playFormat)
            let micFormat = engine.inputNode.outputFormat(forBus: 0)
            guard micFormat.sampleRate > 0,
                  let mono = AVAudioFormat(standardFormatWithSampleRate: micFormat.sampleRate, channels: 1),
                  let converter = AVAudioConverter(from: mono, to: callFormat) else {
                log("Mac mic is not available")
                return false
            }
            if echoCancel {
                // The echo canceller fails to start (-10875) with the mixer's default stereo output.
                engine.connect(engine.mainMixerNode, to: engine.outputNode, format: mono)
            }
            engine.inputNode.installTap(onBus: 0, bufferSize: 960, format: micFormat) { [weak self] buffer, _ in
                self?.sendMic(buffer, mono: mono, converter: converter)
            }
            engine.prepare()
            try engine.start()
            player.play()
            self.engine = engine
            self.player = player
            log("Mac audio on (mic \(Int(micFormat.sampleRate)) Hz, \(micFormat.channelCount) ch, echo cancel \(echoCancel ? "on" : "off"))")
            return true
        } catch {
            log("Mac audio FAILED (echo cancel \(echoCancel ? "on" : "off")): \(error)")
            return false
        }
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        lock.withLock { queued = 0 }
    }

    private func sendMic(_ buffer: AVAudioPCMBuffer, mono: AVAudioFormat, converter: AVAudioConverter) {
        // Echo cancelling can present extra channels; the first one is the processed voice.
        guard let source = buffer.floatChannelData?[0],
              let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength) else { return }
        input.frameLength = buffer.frameLength
        input.floatChannelData![0].update(from: source, count: Int(buffer.frameLength))

        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / mono.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: callFormat, frameCapacity: capacity) else { return }
        var used = false
        converter.convert(to: output, error: nil) { _, status in
            status.pointee = used ? .noDataNow : .haveData
            defer { used = true }
            return used ? nil : input
        }
        let samples = UnsafeBufferPointer(start: output.int16ChannelData![0], count: Int(output.frameLength))
        guard !samples.isEmpty else { return }
        link?.send("A", Data(buffer: samples))

        micPeak = max(micPeak, samples.map { abs(Int32($0)) }.max() ?? 0)
        micFrames += samples.count
        if micFrames >= 80000 {
            log("  your mic level \(micPeak)")
            micPeak = 0
            micFrames = 0
        }
    }

    func play(_ data: Data) {
        let count = data.count / 2
        // Skip audio once about 300 ms is waiting, so the delay cannot build up.
        guard let player, count > 0, lock.withLock({ queued }) < 4800,
              let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        let target = buffer.floatChannelData![0]
        data.withUnsafeBytes { bytes in
            for i in 0..<count {
                target[i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
            }
        }
        lock.withLock { queued += count }
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.queued = max(0, self.queued - count) }
        }
    }
}

let echoCancel = !CommandLine.arguments.contains("--no-echo-cancel")

let micAllowed = DispatchSemaphore(value: 0)
var micGranted = false
AVCaptureDevice.requestAccess(for: .audio) { granted in
    micGranted = granted
    micAllowed.signal()
}
micAllowed.wait()
if !micGranted { log("WARNING: microphone access is off, so callers will not hear you. Allow it in System Settings > Privacy & Security > Microphone") }

// Checks Mac speakers and mic without a phone.
if CommandLine.arguments.contains("--test-audio") {
    let audio = CallAudio(link: nil, echoCancel: echoCancel)
    audio.start()
    RunLoop.main.run(until: Date().addingTimeInterval(6))
    audio.stop()
    exit(0)
}

_ = runAdb(["push", jar, phoneJar])
let server = Process()
server.executableURL = URL(fileURLWithPath: adb)
server.arguments = ["shell", "CLASSPATH=\(phoneJar)", "app_process", "/", "CallServer"]
// Without this adb would swallow the commands typed below.
server.standardInput = FileHandle.nullDevice
let serverOutput = Pipe()
server.standardOutput = serverOutput
server.standardError = serverOutput
do { try server.run() } catch { fail("cannot start the phone server: \(error)") }

var startup = ""
while !startup.contains("READY") {
    let data = serverOutput.fileHandleForReading.availableData
    if data.isEmpty { fail("phone server stopped: \(startup)") }
    startup += String(decoding: data, as: UTF8.self)
}
log("phone: " + startup.trimmingCharacters(in: .whitespacesAndNewlines))
serverOutput.fileHandleForReading.readabilityHandler = { handle in
    let data = handle.availableData
    if data.isEmpty { handle.readabilityHandler = nil } else { log("phone: " + String(decoding: data, as: UTF8.self)) }
}

guard let port = UInt16(runAdb(["forward", "tcp:0", "localabstract:samsung-calls"])) else { fail("adb forward gave no port") }

func quit() -> Never {
    _ = runAdb(["forward", "--remove", "tcp:\(port)"])
    exit(0)
}

let link = PhoneLink(port: port)
let audio = CallAudio(link: link, echoCancel: echoCancel)
log("Connected to phone. Commands: a = answer, h = hang up / decline, m = mute phone mic, u = unmute, q = quit")

Thread.detachNewThread {
    link.receive { type, payload in
        if type == "A" {
            DispatchQueue.main.async { audio.play(payload) }
        } else if type == "S" {
            let text = String(decoding: payload, as: UTF8.self)
            DispatchQueue.main.async {
                log(text)
                if text == "CALL ACTIVE" { audio.start() }
                if text == "IDLE" { audio.stop() }
            }
        }
    }
    DispatchQueue.main.async {
        log("Phone disconnected")
        audio.stop()
        quit()
    }
}

Thread.detachNewThread {
    while let line = readLine() {
        switch line.trimmingCharacters(in: .whitespaces) {
        case "a": link.send("C", Data("answer".utf8))
        case "h": link.send("C", Data("hangup".utf8))
        case "m": link.send("C", Data("mute".utf8))
        case "u": link.send("C", Data("unmute".utf8))
        case "q": DispatchQueue.main.async { audio.stop(); quit() }
        case "": break
        default: log("Commands: a = answer, h = hang up / decline, m = mute phone mic, u = unmute, q = quit")
        }
    }
    DispatchQueue.main.async { audio.stop(); quit() }
}

RunLoop.main.run()
