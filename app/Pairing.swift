import CryptoKit
import Foundation
import Security

/// The keys that let this Mac and the phone recognise each other. Made fresh every time the helper starts.
/// Stored readable only by this user, like adb's own key. The phone's private key is deleted from the Mac once made.
struct Pairing: Codable {
    let password: String
    let macIdentity: Data
    let phoneCertificate: Data
    let port: UInt16
    let name: String
    var address: String?

    private static var file: URL {
        get throws {
            let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("Samsung Calls")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return folder.appendingPathComponent("pairing.json")
        }
    }

    static func load() -> Pairing? {
        guard let file = try? file, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: data)
    }

    func save() throws {
        let file = try Self.file
        // Created with its final permissions, then moved into place.
        let draft = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: draft.path, contents: try JSONEncoder().encode(self),
                                             attributes: [.posixPermissions: 0o600]) else { throw CallError(message: "Cannot save the pairing") }
        _ = try FileManager.default.replaceItemAt(file, withItemAt: draft)
    }

    /// Makes new certificates. Returns the pairing for the Mac and the file for the phone.
    static func make() throws -> (pairing: Pairing, phoneFile: Data) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let password = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).map { String(format: "%02x", $0) }.joined() }

        func openssl(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.currentDirectoryURL = folder
            process.environment = ["PAIRING_PASSWORD": password]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 { throw CallError(message: "Cannot create pairing keys") }
        }
        for side in ["mac", "phone"] {
            try openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", "\(side).key")
            try openssl("req", "-new", "-x509", "-key", "\(side).key", "-sha256", "-days", "3650", "-subj", "/CN=\(side)", "-out", "\(side).pem")
            try openssl("x509", "-in", "\(side).pem", "-outform", "der", "-out", "\(side).der")
            try openssl("pkcs12", "-export", "-inkey", "\(side).key", "-in", "\(side).pem", "-passout", "env:PAIRING_PASSWORD", "-out", "\(side).p12")
        }
        func read(_ name: String) throws -> Data { try Data(contentsOf: folder.appendingPathComponent(name)) }
        let pairing = Pairing(password: password, macIdentity: try read("mac.p12"), phoneCertificate: try read("phone.der"),
                              port: .random(in: 20000...32000), name: "calls-" + String(UInt32.random(in: .min ... .max), radix: 16), address: nil)
        let phoneFile = [password, try read("phone.p12").base64EncodedString(), try read("mac.der").base64EncodedString(),
                         String(pairing.port), pairing.name].joined(separator: "\n") + "\n"
        return (pairing, Data(phoneFile.utf8))
    }

    func identity() throws -> sec_identity_t {
        var items: CFArray?
        let options = [kSecImportExportPassphrase: password, kSecImportToMemoryOnly: true] as [CFString: Any]
        guard SecPKCS12Import(macIdentity as CFData, options as CFDictionary, &items) == errSecSuccess,
              let item = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String],
              let identity = sec_identity_create(item as! SecIdentity) else { throw CallError(message: "Cannot read the pairing") }
        return identity
    }
}
