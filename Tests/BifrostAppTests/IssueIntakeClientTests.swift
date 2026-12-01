import Combine
import CryptoKit
import Foundation
import XCTest
@testable import BifrostApp

private actor IntakeStub {
    enum Reply {
        case response(Int, String, [String: String] = [:])
        case networkError
        case waitForCancellation(XCTestExpectation)
        case created
    }

    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard !replies.isEmpty else {
            XCTFail("Unexpected request")
            throw URLError(.badServerResponse)
        }
        switch replies.removeFirst() {
        case .response(let status, let body, let headers):
            return try response(to: request, status: status, body: body, headers: headers)
        case .networkError:
            throw URLError(.notConnectedToInternet)
        case .waitForCancellation(let started):
            started.fulfill()
            try await Task.sleep(for: .seconds(10))
            XCTFail("Report submission was not cancelled")
            throw URLError(.timedOut)
        case .created:
            let body = try XCTUnwrap(request.httpBody)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let id = try XCTUnwrap(fields["reportId"] as? String)
            return try response(to: request, status: 201, body: #"{"ok":true,"reportId":"\#(id)"}"#)
        }
    }

    private func response(to request: URLRequest, status: Int, body: String, headers: [String: String] = [:]) throws
        -> (Data, HTTPURLResponse) {
        (Data(body.utf8), try XCTUnwrap(HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: headers
        )))
    }
}

final class IssueIntakeClientTests: XCTestCase {
    private let reportID = UUID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testProofOfWorkBitBoundariesAndRealSolutions() async throws {
        XCTAssertTrue(IssueProofOfWork.hasLeadingZeroBits([0xff], difficulty: 0))
        XCTAssertTrue(IssueProofOfWork.hasLeadingZeroBits([0x00, 0xff], difficulty: 8))
        XCTAssertFalse(IssueProofOfWork.hasLeadingZeroBits([0x01, 0x00], difficulty: 8))
        XCTAssertTrue(IssueProofOfWork.hasLeadingZeroBits([0x00, 0x0f], difficulty: 12))
        XCTAssertFalse(IssueProofOfWork.hasLeadingZeroBits([0x00, 0x10], difficulty: 12))
        XCTAssertFalse(IssueProofOfWork.hasLeadingZeroBits([0x00], difficulty: 12))
        XCTAssertTrue(IssueProofOfWork.hasLeadingZeroBits([0x00, 0x00, 0x00, 0xff], difficulty: 24))
        XCTAssertFalse(IssueProofOfWork.hasLeadingZeroBits([0x00, 0x00, 0x01], difficulty: 24))

        let token = "pow-fixture"
        for difficulty in [0, 8, 12] {
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            let result = try await IssueProofOfWork.solve(token: token, difficulty: difficulty) { .now < deadline }
            let nonce = try XCTUnwrap(result)
            let hash = Array(SHA256.hash(data: Data((token + ":" + nonce).utf8)))
            if difficulty == 0 { XCTAssertEqual(nonce, "0") }
            if difficulty >= 8 { XCTAssertEqual(hash[0], 0) }
            if difficulty == 12 { XCTAssertEqual(hash[1] & 0xF0, 0) }
        }
        let expired = try await IssueProofOfWork.solve(token: token, difficulty: 8) { false }
        XCTAssertNil(expired)
    }

    func testInFlightProofOfWorkCanBeCancelled() async {
        let started = expectation(description: "Detached solver reached its first deadline check")
        let continueSolving = DispatchSemaphore(value: 0)
        let task = Task {
            try await IssueProofOfWork.solve(token: "pow-fixture", difficulty: 24) {
                started.fulfill()
                if continueSolving.wait(timeout: .now() + 5) != .success {
                    XCTFail("Cancellation test did not release the solver")
                    return false
                }
                return true
            }
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        continueSolving.signal()
        do {
            _ = try await task.value
            XCTFail("Cancelled proof of work returned a value")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testInvalidChallengeRefreshesOnceAndPreservesReportID() async throws {
        let transport = IntakeStub([challenge("first"), error(400, "invalid_challenge"),
                                    challenge("second"), success(200, duplicate: true)])
        try await submit(transport)
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/v1/challenge", "/v1/reports", "/v1/challenge", "/v1/reports"])
        XCTAssertTrue(requests.allSatisfy { $0.url?.host == "issue-intake.firefungames.workers.dev" })
        for (request, token) in zip([requests[1], requests[3]], ["first", "second"]) {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let payload = try body(request)
            XCTAssertEqual(payload["reportId"] as? String, reportID.uuidString)
            XCTAssertEqual(payload["challengeToken"] as? String, token)
            XCTAssertEqual(payload["challengeNonce"] as? String, "0")
            XCTAssertEqual(payload["message"] as? String, "Issue details")
        }

        let twice = IntakeStub([challenge("first"), error(400, "invalid_challenge"),
                                challenge("second"), error(400, "invalid_challenge")])
        await expect(.invalidChallenge, from: twice)
        let repeatedRequests = await twice.requests
        XCTAssertEqual(repeatedRequests.count, 4)
    }

    func testChallengeIsReplacedBeforePostingIfExpiredOrTooCloseToExpiry() async throws {
        for secondsRemaining in [0.0, 4.0] {
            let transport = IntakeStub([
                challenge("expiring", expiresAt: now.addingTimeInterval(secondsRemaining), serverDate: now),
                challenge("fresh"), success(201)
            ])
            try await submit(transport)
            let requests = await transport.requests
            XCTAssertEqual(requests.map { $0.httpMethod }, ["GET", "GET", "POST"])
            XCTAssertEqual(try body(XCTUnwrap(requests.last))["challengeToken"] as? String, "fresh")
        }
    }

    func testFastLocalClockWithAndWithoutServerDateAcceptsLowercaseReportID() async throws {
        for serverDate in [now, nil] {
            let transport = IntakeStub([challenge("fresh", serverDate: serverDate), success(201, lowercaseID: true)])
            try await submit(transport, localTime: now.addingTimeInterval(5 * 60))
            let requests = await transport.requests
            XCTAssertEqual(requests.map { $0.httpMethod }, ["GET", "POST"])
        }
    }

    func testResponseHandlingAndRetryAfter() async throws {
        let wait = now.addingTimeInterval(45)
        let cases: [(IntakeStub.Reply, IssueIntakeError)] = [
            (error(400, "invalid_report"), .invalidDetails("The service couldn’t accept these details. Check the fields and try again.")),
            (error(400, "invalid_json"), .invalidDetails("The service couldn’t accept these details. Check the fields and try again.")),
            (error(400, "unknown_bad_request"), .invalidDetails("The service couldn’t accept these details. Check the fields and try again.")),
            (error(409, "report_pending", fields: #","retryAfterSeconds":45"#), .pending(wait)),
            (error(409, "report_id_conflict"), .idConflict),
            (error(413, "body_too_large"), .tooLarge),
            (error(415, "unsupported_media_type"), .unsupportedMediaType),
            (error(429, "rate_limited", header: "45", fields: #","retryAfterSeconds":1"#), .rateLimited(wait)),
            (error(429, "duplicate_report", header: "45"), .duplicate),
            (error(502, "delivery_failed"), .deliveryFailed(now.addingTimeInterval(30))),
            (error(503, "service_unavailable", header: "45"), .unavailable(wait)),
            (.networkError, .network),
            (success(200), .invalidResponse)
        ]
        for (reply, expected) in cases {
            let transport = IntakeStub([challenge("test"), reply])
            await expect(expected, from: transport)
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 2, "\(expected)")
        }

        let challengeLimited = IntakeStub([error(429, "rate_limited", header: "45")])
        await expect(.rateLimited(wait), from: challengeLimited)
        let requests = await challengeLimited.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testRetryDeadlineStopsBeforeFetchingNewChallenge() async {
        let transport = IntakeStub([])
        await expect(.retryWindowExpired, from: transport, deadline: now)
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    @MainActor
    func testModelKeepsFailedDraftAndRetriesWithSameID() async throws {
        let expiresAt = Date.now.addingTimeInterval(300)
        let transport = IntakeStub([
            challenge("before-failure", expiresAt: expiresAt), .networkError,
            challenge("after-failure", expiresAt: expiresAt), error(429, "rate_limited", header: "60")
        ])
        let client = IssueIntakeClient(transport: { request in try await transport.send(request) })
        let model = IssueReportModel(appVersion: "0.1.2", os: "macOS 14.0.0", client: client) { "Reviewed diagnostics" }
        model.draft.summary = "Summary"
        model.draft.message = "Issue details"
        model.draft.replyTo = "reply" + "@" + "example.test"
        model.setDiagnostics(true)

        await waitForSubmission(model, action: model.submit)
        XCTAssertEqual(model.attempt?.outcome, .failed(.network))
        XCTAssertEqual(model.draft.summary, "Summary")
        XCTAssertEqual(model.draft.message, "Issue details")
        XCTAssertEqual(model.draft.replyTo, "reply" + "@" + "example.test")
        XCTAssertEqual(model.draft.diagnostics, "Reviewed diagnostics")
        let id = try XCTUnwrap(model.attempt?.id)

        await waitForSubmission(model, action: model.submit)
        XCTAssertEqual(model.attempt?.id, id)
        XCTAssertTrue(model.attempts.rateLimit.map { $0 > .now } ?? false)
        model.draft.summary = "Edited summary"
        model.submit()
        XCTAssertFalse(model.isSubmitting)
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.httpMethod }, ["GET", "POST", "GET", "POST"])
        for request in requests where request.httpMethod == "POST" {
            let payload = try body(request)
            XCTAssertEqual(payload["reportId"] as? String, id.uuidString)
            XCTAssertEqual(payload["logs"] as? String, model.draft.diagnostics)
        }
    }

    @MainActor
    func testCancellingInFlightReportKeepsDraftAndRetriesWithSameID() async throws {
        let started = expectation(description: "First POST is in flight")
        let transport = IntakeStub([
            challenge("before-cancel"), .waitForCancellation(started),
            challenge("after-cancel"), .created
        ])
        let client = IssueIntakeClient(transport: { try await transport.send($0) })
        let model = IssueReportModel(appVersion: "0.1.2", os: "macOS 14.0.0", client: client) { "Reviewed diagnostics" }
        model.draft.message = "Issue details"
        model.setDiagnostics(true)

        model.submit()
        await fulfillment(of: [started], timeout: 5)
        let first = try XCTUnwrap(model.attempt)
        await waitForSubmission(model, action: model.cancel)
        XCTAssertEqual(model.attempt?.outcome, .failed(.cancelled))
        XCTAssertEqual(model.draft.message, "Issue details")
        XCTAssertEqual(model.draft.diagnostics, "Reviewed diagnostics")

        await waitForSubmission(model, action: model.submit)
        XCTAssertEqual(model.attempt?.outcome, .submitted)
        XCTAssertEqual(model.attempt?.id, first.id)
        XCTAssertEqual(model.attempt?.deadline, first.deadline)
        let requests = await transport.requests
        let posts = requests.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(try posts.map { try body($0)["reportId"] as? String }, [first.id.uuidString, first.id.uuidString])
    }

    @MainActor
    func testRetryWindowEndsExactly23HoursAfterFirstAttempt() async throws {
        let transport = IntakeStub([challenge("first"), .networkError, challenge("last-retry"), .networkError])
        let startedAt = now
        var localTime = startedAt
        let client = IssueIntakeClient(now: { startedAt }, transport: { try await transport.send($0) })
        let model = IssueReportModel(appVersion: "0.1.2", os: "macOS 14.0.0", client: client,
                                     now: { localTime }) { "" }
        model.draft.message = "Issue details"

        await waitForSubmission(model, action: model.submit)
        let first = try XCTUnwrap(model.attempt)
        let expiry = startedAt.addingTimeInterval(23 * 60 * 60)
        XCTAssertEqual(first.deadline, expiry)
        localTime = expiry.addingTimeInterval(-1)
        await waitForSubmission(model, action: model.submit)
        XCTAssertEqual(model.attempt?.id, first.id)
        XCTAssertEqual(model.attempt?.deadline, expiry)

        localTime = expiry
        model.submit()
        XCTAssertFalse(model.isSubmitting)
        XCTAssertEqual(model.formError, IssueIntakeError.retryWindowExpired.localizedDescription)
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.httpMethod }, ["GET", "POST", "GET", "POST"])
    }

    @MainActor
    func testOversizedReportRequiresEditingAndTurningOffLogsUsesNewID() async throws {
        let transport = IntakeStub([
            challenge("with-logs"), error(413, "body_too_large"), challenge("without-logs"), .created
        ])
        let client = IssueIntakeClient(transport: { try await transport.send($0) })
        let model = IssueReportModel(appVersion: "0.1.2", os: "macOS 14.0.0", client: client) { "Reviewed diagnostics" }
        model.draft.message = "Issue details"
        model.setDiagnostics(true)

        await waitForSubmission(model, action: model.submit)
        let rejected = try XCTUnwrap(model.attempt)
        XCTAssertEqual(rejected.outcome, .failed(.tooLarge))
        XCTAssertEqual(rejected.outcome?.allowsRetry, false)
        model.submit()
        XCTAssertFalse(model.isSubmitting)

        model.setDiagnostics(false)
        XCTAssertNil(model.attempt)
        await waitForSubmission(model, action: model.submit)
        let accepted = try XCTUnwrap(model.attempt)
        XCTAssertEqual(accepted.outcome, .submitted)
        XCTAssertNotEqual(accepted.id, rejected.id)
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.httpMethod }, ["GET", "POST", "GET", "POST"])
        let sent = try requests.filter { $0.httpMethod == "POST" }.map(body)
        XCTAssertEqual(sent.first?["logs"] as? String, "Reviewed diagnostics")
        XCTAssertNil(sent.last?["logs"])
        XCTAssertEqual(sent.last?["includeLogs"] as? Bool, false)
    }

    @MainActor
    func testInvalidDetailsAndMediaTypeRequireEditingBeforeSubmission() async throws {
        for (status, code) in [(400, "invalid_report"), (415, "unsupported_media_type")] {
            let transport = IntakeStub([challenge("rejected"), error(status, code), challenge("edited"), .created])
            let client = IssueIntakeClient(transport: { try await transport.send($0) })
            let model = IssueReportModel(appVersion: "0.1.2", os: "macOS 14.0.0", client: client) { "" }
            model.draft.message = "Issue details"
            await waitForSubmission(model, action: model.submit)
            let rejected = try XCTUnwrap(model.attempt)
            XCTAssertEqual(rejected.outcome?.allowsRetry, false)
            model.draft.message += " "
            model.submit()
            XCTAssertFalse(model.isSubmitting)

            model.draft.message = "Edited details"
            await waitForSubmission(model, action: model.submit)
            XCTAssertEqual(model.attempt?.outcome, .submitted)
            XCTAssertNotEqual(model.attempt?.id, rejected.id)
        }
    }

    @MainActor
    func testDuplicateReportOffersNewReportAndRejectsRetry() async throws {
        let transport = IntakeStub([challenge("duplicate"), error(429, "duplicate_report", header: "60")])
        let client = IssueIntakeClient(transport: { try await transport.send($0) })
        let model = IssueReportModel(appVersion: "0.1.2", os: "macOS 14.0.0", client: client) { "" }
        model.draft.message = "Issue details"

        await waitForSubmission(model, action: model.submit)
        let duplicate = try XCTUnwrap(model.attempt)
        XCTAssertEqual(duplicate.outcome, .failed(.duplicate))
        XCTAssertEqual(duplicate.outcome?.offersNewReport, true)
        XCTAssertNil(model.attempts.retryDate(for: duplicate))
        model.submit()
        XCTAssertFalse(model.isSubmitting)
        model.startNewReport()
        XCTAssertTrue(model.draft.message.isEmpty)
        XCTAssertNil(model.attempt)
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.httpMethod }, ["GET", "POST"])
    }

    @MainActor
    private func waitForSubmission(_ model: IssueReportModel, action: () -> Void) async {
        let finished = expectation(description: "Submission finished")
        let observation = model.$isSubmitting.dropFirst().filter { !$0 }.sink { _ in finished.fulfill() }
        action()
        await fulfillment(of: [finished], timeout: 5)
        observation.cancel()
    }

    private func submit(_ transport: IntakeStub, deadline: Date? = nil, localTime: Date? = nil) async throws {
        let currentDate = localTime ?? now
        let client = IssueIntakeClient(now: { currentDate }, transport: { request in try await transport.send(request) })
        var draft = IssueReportDraft()
        draft.message = "Issue details"
        let details = try draft.validated(appVersion: "0.1.2", os: "macOS 14.0.0")
        try await client.submit(details, reportID: reportID, retryDeadline: deadline ?? currentDate.addingTimeInterval(86_400))
    }

    private func expect(_ error: IssueIntakeError, from transport: IntakeStub, deadline: Date? = nil,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await submit(transport, deadline: deadline)
            XCTFail("Expected \(error)", file: file, line: line)
        } catch let actual {
            XCTAssertEqual(actual as? IssueIntakeError, error, file: file, line: line)
        }
    }

    private func challenge(_ token: String, expiresAt: Date? = nil, serverDate: Date? = nil) -> IntakeStub.Reply {
        let date = ISO8601DateFormatter().string(from: expiresAt ?? now.addingTimeInterval(300))
        var headers: [String: String] = [:]
        if let serverDate {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            headers["Date"] = formatter.string(from: serverDate)
        }
        return .response(200, #"{"token":"\#(token)","difficulty":0,"expiresAt":"\#(date)"}"#, headers)
    }

    private func success(_ status: Int, duplicate: Bool = false, lowercaseID: Bool = false) -> IntakeStub.Reply {
        let id = lowercaseID ? reportID.uuidString.lowercased() : reportID.uuidString
        return .response(status, #"{"ok":true,"reportId":"\#(id)","duplicate":\#(duplicate)}"#)
    }

    private func error(_ status: Int, _ code: String, header: String? = nil, fields: String = "") -> IntakeStub.Reply {
        .response(status, #"{"ok":false,"error":"\#(code)","message":"service response"\#(fields)}"#,
                  header.map { ["Retry-After": $0] } ?? [:])
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
    }
}
