import Foundation

struct IssueReportDraft {
    var summary = ""
    var message = ""
    var replyTo = ""
    private(set) var diagnostics: String?

    var includeLogs: Bool { diagnostics != nil }

    mutating func setDiagnostics(_ enabled: Bool, preview: () -> String) {
        diagnostics = enabled ? preview() : nil
    }

    func validated(appVersion: String, os: String) throws -> IssueReportDetails {
        let version = try Self.line(appVersion, limit: 64, error: "Bifrost’s version is invalid.")
        let unprefixedVersion = Self.withoutVersionPrefix(version)
        guard !unprefixedVersion.isEmpty else { throw IssueIntakeError.invalidDetails("Bifrost’s version is missing.") }

        let system = try Self.line(os, limit: 120, error: "The macOS version is invalid.")
        let title = try Self.line(summary, limit: 160, error: "Use one line of up to 160 UTF-16 units for the summary.")
        let description = Self.trim(message)
        guard !description.isEmpty, description.utf16.count <= 4_000 else {
            throw IssueIntakeError.invalidDetails("Enter a description between 1 and 4,000 UTF-16 units.")
        }
        let emailError = "Enter one plain email address, or leave the reply field blank."
        let email = try Self.line(replyTo, limit: 254, error: emailError)
        if !email.isEmpty {
            let pattern = #"\A[a-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\.[a-z0-9!#$%&'*+/=?^_`{|}~-]+)*@(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z"#
            guard email.utf8.allSatisfy({ $0 < 128 }),
                  email.prefix(while: { $0 != "@" }).count <= 64,
                  email.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else {
                throw IssueIntakeError.invalidDetails(emailError)
            }
        }
        guard (diagnostics?.utf8.count ?? 0) <= IssueReportDetails.maximumLogBytes else {
            throw IssueIntakeError.tooLarge
        }
        let details = IssueReportDetails(appVersion: unprefixedVersion, os: system, summary: title,
                                         message: description, replyTo: email, logs: diagnostics)
        // Reject bodies already over the limit before requesting a real challenge.
        _ = try details.body(reportID: UUID(), token: "", nonce: "")
        return details
    }

    func copiedReport(appVersion: String, os: String, reportID: UUID) -> String {
        """
        Project: \(IssueReportDetails.project)
        Version: \(Self.withoutVersionPrefix(Self.trim(appVersion)))
        OS: \(os)
        Report ID: \(reportID.uuidString)
        Summary: \(summary)

        \(message)
        """
    }

    // Match the Worker’s ECMAScript trim rules for the strings used in report identity.
    private static let whitespace = CharacterSet(charactersIn: "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")

    private static func trim(_ value: String) -> String {
        value.trimmingCharacters(in: whitespace)
    }

    private static func withoutVersionPrefix(_ version: String) -> String {
        guard version.first == "v" || version.first == "V" else { return version }
        return String(version.dropFirst())
    }

    private static func line(_ value: String, limit: Int, error: String) throws -> String {
        let trimmed = trim(value)
        guard !trimmed.utf8.contains(10), !trimmed.utf8.contains(13), trimmed.utf16.count <= limit else {
            throw IssueIntakeError.invalidDetails(error)
        }
        return trimmed
    }
}

struct IssueReportDetails {
    static let project = "bifrost-mac"
    static let maximumLogBytes = 50_000
    static let maximumBodyBytes = 65_536

    let appVersion: String
    let os: String
    let summary: String
    let message: String
    let replyTo: String
    let logs: String?

    private var fields: [String: Any] {
        var fields: [String: Any] = [
            "project": Self.project, "appVersion": appVersion, "message": message,
            "includeLogs": logs != nil
        ]
        if !os.isEmpty { fields["os"] = os }
        if !summary.isEmpty { fields["summary"] = summary }
        if !replyTo.isEmpty { fields["replyTo"] = replyTo }
        fields["logs"] = logs
        return fields
    }

    func identity() throws -> Data {
        // Swift strings compare canonically equivalent Unicode as equal. Compare
        // encoded bytes so a retry preserves the exact content the Worker saw.
        try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    func body(reportID: UUID, token: String, nonce: String) throws -> Data {
        var fields = fields
        fields["reportId"] = reportID.uuidString
        fields["challengeToken"] = token
        fields["challengeNonce"] = nonce
        let body = try JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes])
        guard body.count <= Self.maximumBodyBytes else { throw IssueIntakeError.tooLarge }
        return body
    }
}
