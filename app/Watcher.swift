import Foundation
import Network

/// Keeps listening for one kind of Bonjour service, so the app hears the phone as soon as it announces itself.
/// An announcement is only a hint to try connecting. The certificates decide who is trusted.
final class PhoneWatcher {
    private let type: String
    private let changed: () -> Void
    private let lock = NSLock()
    private var found: [String: NWEndpoint] = [:]
    private var browser: NWBrowser?

    /// `changed` runs on the main thread whenever a service appears, changes or leaves.
    init(type: String, changed: @escaping () -> Void) {
        self.type = type
        self.changed = changed
    }

    func start() {
        let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: NWParameters())
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var services: [String: NWEndpoint] = [:]
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint { services[name] = result.endpoint }
            }
            self.lock.withLock { self.found = services }
            self.changed()
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                log("Listening for the phone failed: \(error)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self?.start() }
            }
        }
        browser.start(queue: .main)
    }

    /// Services with this name, or renamed by the phone to "name (2)" because another device used it.
    /// Limited, so a device pretending to be many phones cannot keep the app busy.
    func services(named name: String) -> [NWEndpoint] {
        lock.withLock {
            found.filter { $0.key.hasPrefix(name) }.sorted { $0.key < $1.key }.prefix(3).map(\.value)
        }
    }

    func names(startingWith name: String) -> Set<String> {
        lock.withLock { Set(found.keys.filter { $0.hasPrefix(name) }) }
    }

    var isEmpty: Bool { lock.withLock { found.isEmpty } }
}
