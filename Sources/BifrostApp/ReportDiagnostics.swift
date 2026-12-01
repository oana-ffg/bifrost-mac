import Foundation

enum BridgeMethod: String {
    case status
    case calendarList = "calendar.list"
    case calendarEvents = "calendar.events"
    case uiOpen = "ui.open"
    case loginSet = "login.set"
    case automationCheck = "automation.check"
    case permissionsRequest = "permissions.request"
}

final class AccessLog {
    struct Entry {
        let time: Date
        let pid: Int32
        let method: String
        let success: Bool
        let count: Int?
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func append(pid: Int32, method: String, success: Bool, count: Int?) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(Entry(time: .now, pid: pid, method: method, success: success, count: count))
        entries = Array(entries.suffix(40))
    }

    func read() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func localDiagnostics() -> [[String: Any]] {
        let formatter = ISO8601DateFormatter()
        return read().map { entry in
            var fields: [String: Any] = [
                "time": formatter.string(from: entry.time), "pid": entry.pid,
                "method": entry.method, "success": entry.success
            ]
            fields["count"] = entry.count
            return fields
        }
    }
}

enum ReportDiagnostics {
    static var os: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    private static var architecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }

    static func render(appVersion: String, calendar: CalendarService.Permission, serverListening: Bool,
                       cliExecutable: Bool, recentAccess: [AccessLog.Entry]) -> String {
        let version = appVersion.range(of: #"\A[vV]?[0-9][0-9a-zA-Z.+-]{0,62}\z"#, options: .regularExpression) == nil
            ? "unknown" : appVersion
        let formatter = ISO8601DateFormatter()
        var lines = [
            "Bifrost version: \(version)",
            "Operating system: \(os)",
            "Architecture: \(architecture)",
            "Calendar permission: \(calendar.rawValue)",
            "Local server: \(serverListening ? "listening" : "unavailable")",
            "Bundled CLI: \(cliExecutable ? "executable present" : "executable unavailable")",
            "",
            "Recent local access outcomes"
        ]
        for entry in recentAccess.suffix(40) {
            // Local clients can provide arbitrary method strings. Only render fixed names.
            let method = BridgeMethod(rawValue: entry.method)?.rawValue ?? "unknown"
            let outcome = entry.success ? "success" : "failure"
            let count = entry.count.map { " count=\($0)" } ?? ""
            lines.append("\(formatter.string(from: entry.time)) \(method) \(outcome)\(count)")
        }
        if recentAccess.isEmpty { lines.append("No recent requests.") }
        return lines.joined(separator: "\n")
    }
}
