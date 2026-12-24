import Foundation

/// A site whose calls aren't recorded: a host with its subdomains, and maybe a port and the start of a path.
struct ExcludedSite: Equatable, Identifiable {
    /// As typed, without what doesn't matter: "example.com/app".
    let text: String
    private let host: String
    private let port: Int?
    /// Decoded, without the slash at the end: empty for the whole host.
    private let path: String

    var id: String { text }

    // The same site however it was typed.
    static func == (a: Self, b: Self) -> Bool { a.host == b.host && a.port == b.port && a.path == b.path }

    /// None if it doesn't read as a host.
    init?(_ input: String) {
        var site = input.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        if let scheme = site.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) { site = site[scheme.upperBound...] }
        site = site.prefix { $0 != "?" && $0 != "#" }
        if site.hasPrefix("*.") { site = site.dropFirst(2) }
        while site.hasSuffix("/") || site.hasSuffix("*") { site = site.dropLast() }

        let address = site.prefix { $0 != "/" }
        guard !address.hasSuffix(":"), // another scheme, or a port left out
              let url = URLComponents(string: "http://\(site)"), url.user == nil, let host = Self.host(of: url),
              host.hasPrefix("[") || host.wholeMatch(of: /[a-z0-9_-]+(\.[a-z0-9_-]+)*/) != nil, // an IPv6 address was checked already
              url.port.map({ 1...65535 ~= $0 }) ?? true else { return nil }
        text = address.lowercased() + site[address.endIndex...]
        self.host = host
        port = url.port
        path = Self.path(of: url)
    }

    func matches(_ page: String) -> Bool {
        guard let url = URLComponents(string: page), let host = Self.host(of: url),
              host == self.host || host.hasSuffix("." + self.host) else { return false }
        if let port, port != url.port ?? ["http": 80, "https": 443][url.scheme?.lowercased()] { return false }
        let path = Self.path(of: url)
        return self.path.isEmpty || path == self.path || path.hasPrefix(self.path + "/")
    }

    /// In Punycode, as browsers give it for a name in another script.
    private static func host(of url: URLComponents) -> String? { url.encodedHost?.lowercased() }

    private static func path(of url: URLComponents) -> String { url.percentEncodedPath.removingPercentEncoding ?? url.percentEncodedPath }

    static var saved: [ExcludedSite] {
        get { (UserDefaults.standard.stringArray(forKey: "excludedSites") ?? []).compactMap(ExcludedSite.init) }
        set { UserDefaults.standard.set(newValue.map(\.text), forKey: "excludedSites") }
    }
}

/// The browsers whose call was passed over for an excluded site. The detector sees one call per browser,
/// so a call joined after the excluded page, with the microphone still open, wouldn't start anew:
/// the tabs are looked at again until a call site that isn't excluded is in front.
final class PassedOverCalls {
    // ponytail: a look every few seconds, an osascript each; tab events would take a browser extension.
    private let interval: Duration
    private var checks: [MeetingApp: Task<Void, Never>] = [:]

    init(checkingEvery interval: Duration = .seconds(5)) { self.interval = interval }

    /// Calls `left` once, when the browser has left the excluded site for a call site. Any other page in
    /// front says nothing: the excluded one may still have the microphone behind it. Nor do tabs that can't be read now.
    func watch(_ browser: MeetingApp, look: @escaping () async -> (app: MeetingApp, page: MeetingApp.CallPage), left: @escaping (MeetingApp) async -> Void) {
        checks[browser]?.cancel()
        checks[browser] = Task {
            while true {
                try? await Task.sleep(for: interval, tolerance: interval / 5)
                guard !Task.isCancelled else { return }
                let (app, page) = await look()
                guard !Task.isCancelled else { return }
                guard case .call = page else { continue }
                checks[browser] = nil // before the recording starts, which stops the checks: not this task
                return await left(app)
            }
        }
    }

    func stop(_ browser: MeetingApp) { checks.removeValue(forKey: browser)?.cancel() }

    func stopAll() {
        checks.values.forEach { $0.cancel() }
        checks = [:]
    }
}
