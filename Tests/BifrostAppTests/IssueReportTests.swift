import Foundation
import XCTest
@testable import BifrostApp

final class IssueReportTests: XCTestCase {
    let reportID = UUID()

    func testDiagnosticsDefaultOffAndOnlyCollectWhenEnabled() throws {
        var draft = IssueReportDraft()
        draft.message = " Calendar preflight failed. "
        XCTAssertFalse(draft.includeLogs)
        XCTAssertNil(draft.diagnostics)

        var calls = 0
        func collect() -> String {
            calls += 1
            return "Reviewed diagnostics\nCalendar permission: denied"
        }

        let initial = try json(draft)
        XCTAssertEqual(Set(initial.keys), ["project", "appVersion", "os", "message", "includeLogs", "reportId",
                                            "challengeToken", "challengeNonce"])
        XCTAssertEqual(initial["includeLogs"] as? Bool, false)
        XCTAssertEqual(initial["reportId"] as? String, reportID.uuidString)
        XCTAssertEqual(initial["project"] as? String, "bifrost-mac")
        XCTAssertEqual(initial["appVersion"] as? String, "0.1.2")
        XCTAssertEqual(initial["os"] as? String, "macOS 14.0.0")
        XCTAssertEqual(initial["message"] as? String, "Calendar preflight failed.")
        XCTAssertEqual(calls, 0)

        draft.setDiagnostics(true, preview: collect)
        let optedIn = try json(draft)
        XCTAssertEqual(optedIn["includeLogs"] as? Bool, true)
        XCTAssertEqual(optedIn["logs"] as? String, draft.diagnostics)
        draft.setDiagnostics(false, preview: collect)
        XCTAssertFalse(draft.includeLogs)
        XCTAssertNil(try json(draft)["logs"])
        XCTAssertEqual(calls, 1)
    }

    func testValidationAndPrivateFallbackFields() throws {
        var draft = IssueReportDraft()
        XCTAssertThrowsError(try json(draft))
        draft.summary = " Calendar access \r\n"
        draft.message = "First line\nSecond line"
        let email = "reply+calendar" + "@" + "example.test"
        draft.replyTo = " " + email + " \r\n"
        draft.setDiagnostics(true) { "Private reviewed logs" }
        let payload = try json(draft)
        XCTAssertEqual(payload["summary"] as? String, "Calendar access")
        XCTAssertEqual(payload["message"] as? String, draft.message)
        XCTAssertEqual(payload["replyTo"] as? String, email)
        let copy = draft.copiedReport(appVersion: "0.1.2", os: "macOS 14.0.0", reportID: reportID)
        for expected in [draft.summary, draft.message, "bifrost-mac", "0.1.2", "macOS 14.0.0", reportID.uuidString] {
            XCTAssertTrue(copy.contains(expected))
        }
        XCTAssertFalse(copy.contains(email))
        XCTAssertFalse(copy.contains("Private reviewed logs"))

        for invalid in ["Jane <" + email + ">", email + "," + email, "bad\r\n" + email, "é" + email,
                        String(repeating: "a", count: 65) + "@" + "example.test"] {
            draft.replyTo = invalid
            XCTAssertThrowsError(try json(draft), invalid)
        }
        draft.replyTo = ""
        draft.summary = "Invalid\nsummary"
        XCTAssertThrowsError(try json(draft))
        draft.summary = String(repeating: "🍎", count: 80)
        draft.message = String(repeating: "🍎", count: 2_000)
        XCTAssertNoThrow(try json(draft))
        draft.summary += "a"
        XCTAssertThrowsError(try json(draft))
        draft.summary = ""
        draft.message += "a"
        XCTAssertThrowsError(try json(draft))
    }

    func testCopiedAndSubmittedVersionsRemoveAtMostOnePrefix() throws {
        var draft = IssueReportDraft()
        draft.message = "Issue details"
        for (input, expected) in [("0.1.2", "0.1.2"), (" v0.1.2 ", "0.1.2"), ("Vv0.1.2", "v0.1.2")] {
            let details = try draft.validated(appVersion: input, os: "macOS 14.0.0")
            XCTAssertEqual(details.appVersion, expected)
            let copy = draft.copiedReport(appVersion: input, os: "macOS 14.0.0", reportID: reportID)
            XCTAssertEqual(copy.components(separatedBy: "\n").dropFirst().first, "Version: " + expected)
        }
    }

    func testStrictUTF8LimitsIncludeJSONEscapingAndChallenge() throws {
        var draft = IssueReportDraft()
        draft.message = "Problem"
        draft.setDiagnostics(true) { String(repeating: "é", count: 25_000) }
        let details = try validated(draft)
        let base = try details.body(reportID: reportID, token: "", nonce: "0").count
        let capacity = IssueReportDetails.maximumBodyBytes - base
        // Every NUL in a JSON string contributes six serialized UTF-8 bytes.
        let token = String(repeating: "\0", count: capacity / 6) + String(repeating: "a", count: capacity % 6)
        XCTAssertEqual(try details.body(reportID: reportID, token: token, nonce: "0").count, 65_536)
        XCTAssertThrowsError(try details.body(reportID: reportID, token: token, nonce: "00")) {
            XCTAssertEqual($0 as? IssueIntakeError, .tooLarge)
        }

        draft.setDiagnostics(true) { String(repeating: "é", count: 25_001) }
        XCTAssertThrowsError(try validated(draft)) { XCTAssertEqual($0 as? IssueIntakeError, .tooLarge) }
        draft.setDiagnostics(true) { String(repeating: "é", count: 25_000) }
        draft.message = String(repeating: "\0", count: 4_000)
        XCTAssertThrowsError(try validated(draft)) { XCTAssertEqual($0 as? IssueIntakeError, .tooLarge) }
    }

    func testReviewedDiagnosticsOnlyContainAllowlistedFields() {
        let log = AccessLog()
        for _ in 0..<40 {
            log.append(pid: 72_613, method: "calendar.events", success: true)
        }
        let privateInput = ["Family Calendar", "Secret event", "Private notes", "Home address", "Attendee name",
                            "/" + "Users" + "/private/person", "Bearer sensitive-token"]
        log.append(pid: 72_613, method: privateInput.joined(separator: " "), success: false)

        let entries = log.read()
        XCTAssertEqual(entries.count, 40)
        XCTAssertTrue(log.localDiagnostics().allSatisfy { Set($0.keys) == ["time", "pid", "method", "success"] })
        let preview = ReportDiagnostics.render(appVersion: "0.1.2", calendar: .denied,
                                               cliExecutable: false, recentAccess: entries)
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif
        let formatter = ISO8601DateFormatter()
        var expected = [
            "Bifrost version: 0.1.2",
            "Operating system: " + ReportDiagnostics.os,
            "Architecture: " + architecture,
            "Calendar permission: denied",
            "Bundled CLI: executable unavailable",
            "",
            "Recent local access outcomes"
        ]
        expected += entries.dropLast().map { formatter.string(from: $0.time) + " calendar.events success" }
        if let last = entries.last {
            expected.append(formatter.string(from: last.time) + " unknown failure")
        }
        XCTAssertEqual(preview, expected.joined(separator: "\n"))

        let unsafeVersion = ReportDiagnostics.render(appVersion: privateInput.joined(separator: " "), calendar: .unknown,
                                                     cliExecutable: true, recentAccess: [])
        XCTAssertEqual(unsafeVersion, """
        Bifrost version: unknown
        Operating system: \(ReportDiagnostics.os)
        Architecture: \(architecture)
        Calendar permission: unknown
        Bundled CLI: executable present

        Recent local access outcomes
        No recent requests.
        """)
    }

    func testReportIdentityUsesExactDetailsAndPreservesRetryState() throws {
        var draft = IssueReportDraft()
        draft.message = "é"
        let original = try validated(draft).identity()
        draft.message = "e\u{301}"
        let edited = try validated(draft).identity()
        XCTAssertNotEqual(original, edited)

        var attempts = IssueReportAttempts()
        let now = Date()
        let first = attempts.begin(original, now: now)
        let uuid = first.id.uuidString.split(separator: "-")
        XCTAssertEqual(uuid[2].first, "4")
        let retry = now.addingTimeInterval(60)
        attempts.record(.failed(.rateLimited(retry)), for: original)
        XCTAssertEqual(attempts.retryDate(for: attempts[edited]), retry)
        XCTAssertEqual(attempts.begin(original, now: retry).id, first.id)
        XCTAssertEqual(attempts[original]?.deadline, now.addingTimeInterval(23 * 60 * 60))
        XCTAssertNotEqual(attempts.begin(edited, now: retry).id, first.id)

        attempts.allowSeparateReport(for: original)
        XCTAssertEqual(attempts[original]?.id, first.id)
        attempts.record(.failed(.idConflict), for: original)
        attempts.allowSeparateReport(for: original)
        XCTAssertNotEqual(attempts.begin(original, now: retry).id, first.id)
    }

    private func validated(_ draft: IssueReportDraft) throws -> IssueReportDetails {
        try draft.validated(appVersion: " v0.1.2 ", os: "macOS 14.0.0")
    }

    private func json(_ draft: IssueReportDraft) throws -> [String: Any] {
        let body = try validated(draft).body(reportID: reportID, token: "token", nonce: "0")
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }
}
