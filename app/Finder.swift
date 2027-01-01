import Foundation

/// Looks up the address of the phone's Wireless debugging, whose port changes each time it is turned on.
/// adb should do this itself, but does not always do so after a Wi-Fi drop.
final class PhoneFinder: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private var browser: NetServiceBrowser?
    private var services: [NetService] = []
    private var addresses: [String] = []
    private let lock = NSLock()

    /// Blocks for up to four seconds, so call it off the main thread.
    static func debuggingAddresses() -> [String] {
        let finder = PhoneFinder()
        DispatchQueue.main.async {
            // It delivers results on the thread that creates it, which must have a run loop.
            let browser = NetServiceBrowser()
            finder.browser = browser
            browser.delegate = finder
            browser.searchForServices(ofType: "_adb-tls-connect._tcp.", inDomain: "local.")
        }
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.2)
            if finder.lock.withLock({ !finder.addresses.isEmpty }) { break }
        }
        DispatchQueue.main.async {
            finder.browser?.stop()
            finder.services.forEach { $0.stop() }
        }
        return finder.lock.withLock { finder.addresses }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        for data in sender.addresses ?? [] {
            let ip: String? = data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress, bytes.count >= MemoryLayout<sockaddr_in>.size,
                      base.assumingMemoryBound(to: sockaddr.self).pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var address = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &address, &text, socklen_t(INET_ADDRSTRLEN))
                return String(cString: text)
            }
            if let ip { lock.withLock { addresses.append("\(ip):\(sender.port)") } }
        }
    }
}
