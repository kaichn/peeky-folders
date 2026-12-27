import Foundation
import Network

/// Opt-in, anonymous usage count. GitHub counts how often each of these three release files is
/// downloaded: once per install, once per active day and once per active month. Nothing is uploaded.
enum UsageCount {
    static let key = "shareUsageCount"

    enum Signal: String, CaseIterable {
        case install = "ushoz9r0dj1xzeipj1muwjr04fbaa7p0886xrpvo.bin"
        case day = "rfg00qiw2sff6bm0wu3g83enq3tp5jvx81izgw2y.bin"
        case month = "8be3i63a936xikemlogq77od7qg311rjg4mo0lpw.bin"
        var lastKey: String { "usageCount.\(self)" }
    }

    private static let base = URL(string: "https://github.com/kaichn/peeky-folders/releases/download/usage-count/")!
    private static let monitor = NWPathMonitor()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var inFlight: Set<Signal> = []
    nonisolated(unsafe) private static var monitoring = false

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Call on launch, when the setting is turned on, and when the day changes.
    static func sendIfDue() {
        guard enabled else { return }
        startMonitoring()
        if monitor.currentPath.status == .satisfied { send() }
    }

    /// Fetches each due signal. Only called with a connection, so nothing is attempted offline.
    private static func send() {
        let today = Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let toSend = lock.withLock {
            due(today: today) { UserDefaults.standard.string(forKey: $0.lastKey) }
                .filter { inFlight.insert($0).inserted }
        }
        for signal in toSend {
            Task {
                let (_, response) = (try? await URLSession(configuration: .ephemeral)
                    .data(from: base.appendingPathComponent(signal.rawValue))) ?? (Data(), URLResponse())
                if (response as? HTTPURLResponse)?.statusCode == 200 {
                    UserDefaults.standard.set(today, forKey: signal.lastKey)
                }
                lock.withLock { _ = inFlight.remove(signal) }
            }
        }
    }

    /// Watches reachability once, so a launch while offline still counts when a connection returns.
    private static func startMonitoring() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !monitoring else { return false }
            monitoring = true
            return true
        }
        guard shouldStart else { return }
        monitor.pathUpdateHandler = { path in
            if path.status == .satisfied, enabled { send() }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    /// `today` and the stored days look like "2026-12-27" (local time).
    static func due(today: String, last: (Signal) -> String?) -> [Signal] {
        Signal.allCases.filter {
            switch $0 {
            case .install: last($0) == nil
            case .day: last($0) != today
            case .month: last($0)?.prefix(7) != today.prefix(7)
            }
        }
    }
}
