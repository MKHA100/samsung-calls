import AppKit
import Combine
import SwiftUI

signal(SIGPIPE, SIG_IGN)

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let model = CallModel()
    private var statusItem: NSStatusItem!
    private var panel: NSPanel!
    private var window: NSWindow?
    private var updates: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentViewController = NSHostingController(rootView: CallView(model: model))

        model.$phase.receive(on: DispatchQueue.main).sink { [weak self] in self?.show($0) }.store(in: &updates)
        // The contact name can arrive after the popup opens and make it taller.
        model.$name.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.resizePanel() }.store(in: &updates)
        model.$showKeys.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.resizePanel() }.store(in: &updates)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Hide Samsung Calls", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Samsung Calls", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let mainMenu = NSMenu()
        for submenu in [appMenu, edit, windowMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            mainMenu.addItem(item)
        }
        NSApp.mainMenu = mainMenu
        model.start()
        showWindow()
    }

    private func show(_ phase: CallModel.Phase) {
        let icon: String
        switch phase {
        case .disconnected: icon = "phone.badge.waveform"
        case .ready: icon = "phone"
        case .ringing, .answering: icon = "phone.arrow.down.left.fill"
        case .dialing, .active: icon = "phone.fill"
        }
        statusItem.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: "Samsung Calls")
        statusItem.button?.appearsDisabled = { if case .disconnected = phase { return true } else { return false } }()

        placeCall()
    }

    /// Like an iPhone: the call fills the window if you are using it, otherwise it is a popup.
    private func placeCall() {
        guard model.phase.inCall else {
            model.callInWindow = false
            return panel.orderOut(nil)
        }
        let windowOpen = window.map { $0.isVisible && !$0.isMiniaturized } ?? false
        // A call already in the window stays there while other apps are in front.
        let inWindow = windowOpen && (NSApp.isActive || model.callInWindow)
        if model.callInWindow != inWindow { model.callInWindow = inWindow }
        if inWindow { return panel.orderOut(nil) }
        resizePanel()
        if !panel.isVisible, let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 16, y: screen.maxY - 16))
        }
        panel.orderFrontRegardless()
    }

    private func resizePanel() {
        let top = panel.frame.maxY
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.setContentSize(panel.contentView?.fittingSize ?? NSSize(width: 320, height: 130))
        if panel.isVisible { panel.setFrameTopLeftPoint(NSPoint(x: panel.frame.minX, y: top)) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status: String
        switch model.phase {
        case .disconnected(let reason): status = reason
        case .ready: status = model.isPrivate ? "Phone connected (private link)" : "Phone connected"
        case .ringing, .answering: status = "Incoming call"
        case .dialing: status = "Calling…"
        case .active(let onMac): status = onMac ? "In a call on this Mac" : "In a call on your phone"
        }
        menu.addItem(withTitle: String(status.prefix(80)), action: nil, keyEquivalent: "")
        if model.micDenied { menu.addItem(withTitle: "Microphone access is off", action: nil, keyEquivalent: "") }
        if case .disconnected = model.phase {
            menu.addItem(withTitle: "Connect Now", action: #selector(connectNow), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        if model.phase == .ready {
            menu.addItem(withTitle: "Make a Call…", action: #selector(showKeypad), keyEquivalent: "n").target = self
        }
        menu.addItem(withTitle: "Show Recents and Contacts", action: #selector(showWindow), keyEquivalent: "").target = self
        if model.homeNetwork != nil || model.phase == .ready {
            let title = model.homeNetwork.map { "Private Link on “\($0)”" } ?? "Use Private Link on This Wi-Fi"
            let item = menu.addItem(withTitle: title, action: #selector(toggleHomeNetwork), keyEquivalent: "")
            item.target = self
            item.state = model.homeNetwork == nil ? .off : .on
        }
        if model.homeNetwork != nil {
            let item = menu.addItem(withTitle: "Keep Wireless Debugging On", action: #selector(toggleKeepDebugging), keyEquivalent: "")
            item.target = self
            item.state = model.keepDebugging ? .on : .off
        }
        menu.addItem(withTitle: "Open Phone Links in This App…", action: #selector(usePhoneLinks), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Samsung Calls", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func showWindow() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: PhoneWindow(model: model))
            window.setContentSize(NSSize(width: 720, height: 560))
            window.center()
            window.setFrameAutosaveName("Phone")
            self.window = window
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification,
                         NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                // Checked a moment later, once the window has finished opening or closing.
                NotificationCenter.default.publisher(for: name, object: window).receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in self?.placeCall() }.store(in: &updates)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    @objc private func showKeypad() {
        model.section = .keypad
        showWindow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showWindow() }
        return true
    }

    /// Phone links only fill in the number. Calling always takes a click.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first, url.scheme == "tel" else { return }
        let text = url.absoluteString.dropFirst(4).split(separator: ";").first.map(String.init) ?? ""
        model.dialText = CallModel.dialable(text.removingPercentEncoding ?? "") ?? ""
        showKeypad()
    }

    @objc private func toggleHomeNetwork() {
        model.toggleHomeNetwork()
    }

    @objc private func connectNow() {
        model.connectSoon("you asked")
    }

    @objc private func toggleKeepDebugging() {
        model.toggleKeepDebugging()
    }

    @objc private func usePhoneLinks() {
        // macOS asks the user to confirm this change.
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "tel") { error in
            if let error { log("Phone links not changed: \(error.localizedDescription)") }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.stop()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
