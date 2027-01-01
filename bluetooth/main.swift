import Foundation
import IOBluetooth

setvbuf(stdout, nil, _IOLBF, 0)

func log(_ message: String) {
    let time = Date().formatted(date: .omitted, time: .standard)
    print("[\(time)] \(message)")
}

/// Logs the raw hands-free messages in both directions, with phone numbers masked.
func traceMessages() {
    func show(_ direction: String, _ text: String) {
        let clean = text.replacingOccurrences(of: "[\r\n]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\+?[0-9]{5,}", with: "<number>", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if !clean.isEmpty { log("  \(direction) \(clean)") }
    }
    let cls: AnyClass = IOBluetoothHandsFreeDevice.self

    let receive = NSSelectorFromString("processIncomingData:length:")
    if let method = class_getInstanceMethod(cls, receive) {
        typealias Function = @convention(c) (AnyObject, Selector, UnsafeRawPointer?, UInt) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
        let block: @convention(block) (AnyObject, UnsafeRawPointer?, UInt) -> Void = { object, data, length in
            if let data { show("phone>", String(decoding: UnsafeRawBufferPointer(start: data, count: Int(length)), as: UTF8.self)) }
            original(object, receive, data, length)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    let send = NSSelectorFromString("sendATCommand:timeout:selector:target:")
    if let method = class_getInstanceMethod(cls, send) {
        typealias Function = @convention(c) (AnyObject, Selector, NSString?, Float, Selector?, AnyObject?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
        let block: @convention(block) (AnyObject, NSString?, Float, Selector?, AnyObject?) -> Void = { object, command, timeout, selector, target in
            show("mac>  ", (command as String?) ?? "")
            original(object, send, command, timeout, selector, target)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
}

/// First paired phone, or the paired device whose name contains `name`.
func findPhone(named name: String?) -> IOBluetoothDevice? {
    let paired = (IOBluetoothDevice.pairedDevices() ?? []).compactMap { $0 as? IOBluetoothDevice }
    if let name {
        return paired.first { ($0.name ?? "").localizedCaseInsensitiveContains(name) }
    }
    return paired.first { $0.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorPhone) }
}

final class CallController: NSObject, IOBluetoothHandsFreeDeviceDelegate {
    private(set) var phone: IOBluetoothHandsFreeDevice!

    init?(device: IOBluetoothDevice, wideband: Bool) {
        super.init()
        guard let handsFree = IOBluetoothHandsFreeDevice(device: device, delegate: self) else { return nil }
        phone = handsFree
        // Without codec negotiation the phone opens a basic (CVSD) audio link by itself.
        let negotiation = UInt32(1 << 7) // IOBluetoothHandsFreeDeviceFeatureCodecNegotiation
        log(String(format: "Default Mac features: 0x%x", phone.supportedFeatures))
        if wideband {
            phone.supportedFeatures |= negotiation
        } else {
            phone.supportedFeatures &= ~negotiation
        }
    }

    @objc(handsFree:connected:)
    func handsFree(_ device: IOBluetoothHandsFree!, connected status: NSNumber!) {
        log("Call connection opened (status \(status ?? -1))")
        log(String(format: "Features: Mac 0x%x, phone 0x%x", phone.supportedFeatures, phone.deviceSupportedFeatures))
    }

    @objc(handsFree:disconnected:)
    func handsFree(_ device: IOBluetoothHandsFree!, disconnected status: NSNumber!) {
        log("Call connection closed (status \(status ?? -1))")
    }

    @objc(handsFree:scoConnectionOpened:)
    func handsFree(_ device: IOBluetoothHandsFree!, scoConnectionOpened status: NSNumber!) {
        let code = status?.int32Value ?? -1
        if code == kIOReturnSuccess {
            log("AUDIO link to Mac OPEN")
        } else {
            log(String(format: "AUDIO link to Mac FAILED (0x%08x)", UInt32(bitPattern: code)))
        }
    }

    @objc(handsFree:scoConnectionClosed:)
    func handsFree(_ device: IOBluetoothHandsFree!, scoConnectionClosed status: NSNumber!) {
        log("AUDIO link to Mac closed (status \(status ?? -1))")
    }

    @objc(handsFree:incomingCallFrom:)
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, incomingCallFrom number: String!) {
        log("INCOMING CALL from \(number ?? "unknown"): type a to answer, h to decline")
    }

    @objc(handsFree:ringAttempt:)
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, ringAttempt: NSNumber!) {
        log("Ring \(ringAttempt ?? 0)")
    }

    @objc(handsFree:isCallActive:)
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, isCallActive: NSNumber!) {
        let active = isCallActive?.boolValue == true
        log(active ? "Call active" : "No active call")
        guard active else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let phone = self?.phone, !phone.isSCOConnected() else { return }
            log("No audio link yet. On the phone's call screen, tap Bluetooth and pick this Mac")
        }
    }

    @objc(handsFree:callSetupMode:)
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, callSetupMode: NSNumber!) {
        let names = ["idle", "incoming", "outgoing", "outgoing, ringing"]
        let mode = callSetupMode?.intValue ?? 0
        log("Call setup: \(names.indices.contains(mode) ? names[mode] : String(mode))")
        if mode == 1 { phone?.currentCallList() }
    }

    @objc(handsFree:currentCall:)
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, currentCall: [AnyHashable: Any]!) {
        log("Call from \(currentCall?[IOBluetoothHandsFreeCallNumber] ?? "unknown number")")
    }

    @objc(handsFree:unhandledResultCode:)
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, unhandledResultCode code: String!) {
        log("  (message above not handled by macOS)")
        // The phone proposes a codec with +BCS and waits for the same number back.
        guard let code, code.hasPrefix("+BCS:"),
              let codec = Int(code.dropFirst(5).trimmingCharacters(in: .whitespaces)) else { return }
        log("Accepting codec \(codec)")
        phone.send(atCommand: "AT+BCS=\(codec)")
    }
}

let help = """
  a            answer
  h            hang up / decline
  m            move call audio to Mac
  c            open audio link directly (if m fails)
  p            move call audio to phone
  d <number>   dial
  t <key>      send keypad tone
  s            status
  q            quit
"""

func run(_ line: String, on phone: IOBluetoothHandsFreeDevice) {
    let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
    guard let command = parts.first else { return }
    let argument = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""

    if command == "q" {
        phone.disconnect()
        // Give the disconnect time to reach the phone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) }
        return
    }
    if command == "s" {
        log("connected: \(phone.isConnected), audio on Mac: \(phone.isSCOConnected())")
        return
    }
    guard "ahmcpdt".contains(command), command.count == 1 else {
        print(help)
        return
    }
    guard phone.isConnected else {
        log("Phone is not connected yet")
        return
    }
    switch command {
    case "a": phone.acceptCall()
    case "h": phone.endCall()
    case "m": phone.transferAudioToComputer()
    case "c": phone.connectSCO()
    case "p": phone.transferAudioToPhone()
    case "d" where !argument.isEmpty: phone.dialNumber(argument)
    case "t" where !argument.isEmpty: phone.sendDTMF(argument)
    default: print(help)
    }
}

traceMessages()

var arguments = Array(CommandLine.arguments.dropFirst())
let wideband = arguments.contains("--wideband")
arguments.removeAll { $0 == "--wideband" }

guard let device = findPhone(named: arguments.first) else {
    log("No matching paired phone found")
    exit(1)
}
log("Phone: \(device.name ?? "unnamed")")

guard let calls = CallController(device: device, wideband: wideband) else {
    log("Could not create the hands-free connection")
    exit(1)
}
print(help)
log("Connecting...")
calls.phone.connect()

Thread.detachNewThread {
    while let line = readLine() {
        DispatchQueue.main.async { run(line, on: calls.phone) }
    }
    DispatchQueue.main.async { run("q", on: calls.phone) }
}

RunLoop.main.run()
