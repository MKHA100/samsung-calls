import AppKit
import AVFoundation
import Network

/// Everything the menu and popup show. Used on the main thread only.
final class CallModel: ObservableObject {
    enum Phase: Equatable {
        case disconnected(String)
        case ready
        case ringing
        case answering
        case dialing
        case active(onMac: Bool)

        var inCall: Bool {
            switch self {
            case .disconnected, .ready: false
            case .ringing, .answering, .dialing, .active: true
            }
        }
    }

    @Published private(set) var phase = Phase.disconnected("Connecting…")
    @Published private(set) var name = ""
    @Published private(set) var number = ""
    @Published private(set) var startedAt = Date()
    @Published private(set) var muted = false
    @Published var micDenied = false
    @Published private(set) var contacts: [Contact] = []
    @Published private(set) var loadingContacts = false

    @Published private(set) var recents: [Recent] = []
    @Published private(set) var loadingRecents = false
    @Published var section = Section.recents
    @Published var dialText = ""
    @Published var showKeys = false
    /// Calls show either in the main window or in the popup, never both.
    @Published var callInWindow = false
    @Published private(set) var pressed = ""

    enum Section: String, CaseIterable {
        case recents = "Recents", contacts = "Contacts", keypad = "Keypad"
    }

    struct Recent: Identifiable {
        let id: Int
        let name: String
        let number: String
        let date: Date
        let seconds: Int
        let type: Int
        var missed: Bool { type == 3 }
    }

    struct Contact: Hashable {
        let name: String
        let number: String
    }

    /// The Wi-Fi network on which the private link is used, or nil when off.
    @Published private(set) var homeNetwork = UserDefaults.standard.string(forKey: "homeNetwork")

    @Published private(set) var isPrivate = false
    @Published private(set) var keepDebugging = UserDefaults.standard.bool(forKey: "keepDebugging")
    private var awaitingNetwork = false
    private let network = NWPathMonitor()
    private var wasOnline = true
    private var visiblePhones: Set<String> = []
    private var connecting = false
    private var retryAtOnce = false
    private var failures = 0
    private var lastAttempt = Date.distantPast
    private var retry: Timer?
    private var lastHeard = Date()

    private var session: PhoneSession?
    private var heartbeat: Timer?
    private var activity: NSObjectProtocol?
    private var audio: CallAudio?
    private var useMac = false
    private var stopping = false
    private var incoming: [Contact] = []
    private var names: [String: String] = [:]
    private let ringtone = NSSound(named: "Glass")

    func start() {
        // Otherwise macOS slows the app in the background, delaying heartbeats and incoming calls.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting for calls")
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { self.micDenied = !granted }
        }
        privateLinks.start()
        debuggingServices.start()
        network.pathUpdateHandler = { [weak self] path in self?.networkChanged(path) }
        network.start(queue: .main)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            self.connectSoon("the Mac woke up")
        }
        connect()
    }

    private lazy var privateLinks: PhoneWatcher = PhoneWatcher(type: "_mac-calls._tcp") { [weak self] in
        guard let self, let name = Pairing.load()?.name else { return }
        // Only for new ones: a phone that leaves needs no attempt, and one already refused must not hide the real one.
        let visible = self.privateLinks.names(startingWith: name)
        if !visible.isSubset(of: self.visiblePhones) { self.connectSoon("the phone announced itself") }
        self.visiblePhones = visible
    }

    private lazy var debuggingServices: PhoneWatcher = PhoneWatcher(type: "_adb-tls-connect._tcp") { [weak self] in
        guard let self, !self.debuggingServices.isEmpty else { return }
        self.connectSoon("Wireless debugging is on")
    }

    private func networkChanged(_ path: NWPath) {
        let online = path.status == .satisfied
        defer { wasOnline = online }
        if online, !wasOnline { connectSoon("the Mac joined a network") }
        // Without a network the link is dead, so do not wait 20 seconds to notice.
        if !online, wasOnline, isPrivate { session?.link.disconnect() }
    }

    /// Something suggests the phone is reachable, so try now and start over with short pauses.
    func connectSoon(_ reason: String) {
        guard session == nil, !stopping else { return }
        failures = 0
        if connecting {
            retryAtOnce = true
            return
        }
        log("Trying now: \(reason)")
        // At most one attempt every two seconds, however often the network announces something.
        scheduleConnect(after: max(0, 2 - Date().timeIntervalSince(lastAttempt)))
    }

    private func scheduleConnect(after delay: TimeInterval) {
        retry?.invalidate()
        retry = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in self.connect() }
    }

    private func connect() {
        guard !stopping, session == nil, !connecting, let jar = Bundle.main.path(forResource: "server", ofType: "jar") else { return }
        connecting = true
        retryAtOnce = false
        lastAttempt = Date()
        let home = homeNetwork
        let (privateLinks, debuggingServices) = (privateLinks, debuggingServices)
        Thread.detachNewThread {
            do {
                let session = try PhoneSession(jar: jar, home: home, privateLinks: privateLinks, debugging: debuggingServices)
                DispatchQueue.main.async { self.connected(session) }
                session.link.receive { type, payload in
                    DispatchQueue.main.async { self.received(type, payload) }
                }
                session.close()
                DispatchQueue.main.async { self.disconnected("Phone disconnected") }
            } catch {
                DispatchQueue.main.async { self.disconnected(error.localizedDescription) }
            }
        }
    }

    private func connected(_ session: PhoneSession) {
        log("Connected (\(session.isPrivate ? "private link" : "Wireless debugging"))")
        isPrivate = session.isPrivate
        lastHeard = Date()
        self.session = session
        connecting = false
        failures = 0
        audio = CallAudio(link: session.link, echoCancel: true)
        phase = .ready
        heartbeat = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            session.command("ping")
            // Wi-Fi can vanish without closing the connection. The phone answers every ping.
            if Date().timeIntervalSince(self.lastHeard) > 20 {
                log("The phone stopped answering")
                session.link.disconnect()
            }
        }
        loadContacts()
        loadRecents()
        sendHomeNetwork()
    }

    /// Allows the private link on the phone's current network, or stops using it.
    func toggleHomeNetwork() {
        if homeNetwork != nil {
            setHomeNetwork(nil)
        } else {
            awaitingNetwork = true
            session?.command("network")
        }
    }

    func toggleKeepDebugging() {
        keepDebugging.toggle()
        UserDefaults.standard.set(keepDebugging, forKey: "keepDebugging")
        sendDebugging()
    }

    /// The private link does not need Wireless debugging, so by default it is switched off.
    private func sendDebugging() {
        let needed = keepDebugging || homeNetwork == nil
        session?.command("keepdebugging \(needed ? "on" : "off")")
        if needed || isPrivate { session?.command("debugging \(needed ? "on" : "off")") }
    }

    private func setHomeNetwork(_ name: String?) {
        homeNetwork = name
        UserDefaults.standard.set(name, forKey: "homeNetwork")
        sendHomeNetwork()
    }

    private func sendHomeNetwork() {
        // Debugging first: without a home network it becomes the only way to connect.
        sendDebugging()
        session?.command("home \(homeNetwork ?? "")")
    }

    private func disconnected(_ reason: String) {
        let wasConnected = session != nil
        if phase != .disconnected(reason) { log("Disconnected: \(reason)") }
        endCall()
        audio = nil
        heartbeat?.invalidate()
        session = nil
        loadingContacts = false
        loadingRecents = false
        phase = .disconnected(reason)
        connecting = false
        // Announcements can be missed, for example while the phone sleeps, so keep checking, but less and less often.
        let pauses: [TimeInterval] = wasConnected ? [1] : [5, 15, 30, 60]
        let pause = retryAtOnce ? 2 : pauses[min(failures, pauses.count - 1)]
        if !wasConnected { failures += 1 }
        scheduleConnect(after: pause)
    }

    private func received(_ type: Character, _ payload: Data) {
        lastHeard = Date()
        if type == "A" {
            audio?.play(payload)
            return
        }
        let text = String(decoding: payload, as: UTF8.self)
        if text.hasPrefix("NAME ") {
            // Contact names are shown but never logged. Ignore one that arrives after the call.
            if phase != .ready { name = String(text.dropFirst(5)) }
            return
        }
        if text == "PONG" { return }
        if text.hasPrefix("NETWORK ") {
            if awaitingNetwork, text.count > 8 { setHomeNetwork(String(text.dropFirst(8))) }
            awaitingNetwork = false
            return
        }
        if text == "CONTACTS END" {
            contacts = incoming.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            incoming = []
            loadingContacts = false
            names = Dictionary(contacts.map { (Self.key($0.number), $0.name) }, uniquingKeysWith: { first, _ in first })
            return
        }
        if text.hasPrefix("RECENTS") {
            loadingRecents = false
            recents = text.components(separatedBy: "\n").dropFirst().enumerated().compactMap { index, line in
                let parts = line.components(separatedBy: "\t")
                guard parts.count == 5, let millis = Double(parts[1]) else { return nil }
                return Recent(id: index, name: parts[4], number: parts[0], date: Date(timeIntervalSince1970: millis / 1000),
                              seconds: Int(parts[2]) ?? 0, type: Int(parts[3]) ?? 0)
            }
            return
        }
        if text.hasPrefix("CONTACTS") {
            incoming += text.components(separatedBy: "\n").dropFirst().compactMap { line in
                let parts = line.components(separatedBy: "\t")
                return parts.count == 2 ? Contact(name: parts[0], number: parts[1]) : nil
            }
            return
        }
        log(text)
        if text == "DIAL FAILED", phase == .dialing {
            endCall()
            phase = .ready
        } else if text.hasPrefix("RINGING ") {
            // A second call while talking must not disturb the current one.
            if case .active = phase { return }
            name = ""
            number = String(text.dropFirst(8))
            phase = .ringing
            ringtone?.loops = true
            ringtone?.play()
        } else if text == "CALL ACTIVE" {
            ringtone?.stop()
            startedAt = Date()
            phase = .active(onMac: false)
            if useMac { moveToMac() }
        } else if text == "IDLE" || text == "Stopped ringing" {
            endCall()
            phase = .ready
            // The phone adds a finished call to its history a moment later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.loadRecents() }
        }
    }

    private func endCall() {
        ringtone?.stop()
        audio?.stop()
        audio?.muted = false
        muted = false
        useMac = false
        showKeys = false
        pressed = ""
        name = ""
        number = ""
    }

    func answer() {
        guard phase == .ringing else { return }
        ringtone?.stop()
        useMac = true
        phase = .answering
        session?.command("answer")
    }

    /// Contacts stay in memory only. Reading them takes the phone several seconds.
    func loadContacts() {
        guard !loadingContacts, let session else { return }
        loadingContacts = true
        incoming = []
        session.command("contacts")
    }

    func loadRecents() {
        guard !loadingRecents, let session else { return }
        loadingRecents = true
        session.command("recents")
    }

    /// The last nine digits, so 077… and +9477… count as the same number.
    private static func key(_ number: String) -> String {
        String(number.filter(\.isNumber).suffix(9))
    }

    var callTitle: String {
        if !name.isEmpty { return name }
        return number.isEmpty ? "Unknown caller" : number
    }

    func displayName(_ recent: Recent) -> String {
        if let name = names[Self.key(recent.number)] { return name }
        if !recent.name.isEmpty { return recent.name }
        return recent.number.isEmpty ? "Unknown caller" : recent.number
    }

    func name(for text: String) -> String? {
        let key = Self.key(text)
        return key.count < 9 ? nil : names[key]
    }

    func press(_ key: String) {
        pressed += key
        audio?.press(key)
    }

    func matches(_ text: String) -> [Contact] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return contacts }
        // Saved numbers may start +94 where the typed one starts 0.
        let digits = String((Self.dialable(query + "000") ?? "").dropLast(3).drop { $0 == "0" })
        return contacts.filter {
            $0.name.localizedCaseInsensitiveContains(query) || (!digits.isEmpty && $0.number.contains(digits))
        }
    }

    /// The number to dial if the text is one, ignoring spaces, dashes and brackets.
    static func dialable(_ text: String) -> String? {
        let number = text.filter { !" -()".contains($0) }
        return number.range(of: "^\\+?[0-9]{3,15}$", options: .regularExpression) == nil ? nil : number
    }

    func call(_ contact: Contact) {
        guard phase == .ready else { return }
        name = contact.name
        number = contact.number
        useMac = true
        phase = .dialing
        session?.command("dial \(contact.number)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            guard self.phase == .dialing else { return }
            log("The phone did not start the call")
            self.endCall()
            self.phase = .ready
        }
    }

    func hangUp() {
        ringtone?.stop()
        session?.command("hangup")
    }

    func moveToMac() {
        guard case .active(onMac: false) = phase else { return }
        session?.command("bridge")
        audio?.start()
        phase = .active(onMac: true)
    }

    func moveToPhone() {
        guard case .active(onMac: true) = phase else { return }
        audio?.stop()
        showKeys = false
        setMuted(false)
        session?.command("unbridge")
        phase = .active(onMac: false)
    }

    /// The phone's own mic may still be live during a Mac call, so mute silences both.
    func setMuted(_ value: Bool) {
        muted = value
        audio?.muted = value
        session?.command(value ? "mute" : "unmute")
    }

    func stop() {
        stopping = true
        retry?.invalidate()
        endCall()
        session?.close()
    }
}
