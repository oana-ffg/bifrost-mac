import CryptoKit
import Foundation

enum IssueIntakeError: LocalizedError, Equatable {
    case invalidDetails(String)
    case invalidChallenge
    case pending(Date)
    case idConflict
    case tooLarge
    case rateLimited(Date)
    case duplicate
    case deliveryFailed(Date)
    case unavailable(Date?)
    case unsupportedMediaType
    case invalidResponse
    case network
    case cancelled
    case retryWindowExpired

    var retryDate: Date? {
        switch self {
        case .pending(let date), .rateLimited(let date), .deliveryFailed(let date): return date
        case .unavailable(let date): return date
        default: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidDetails(let message): return message
        case .invalidChallenge: return "The reporting service couldn’t verify the request. Try again."
        case .pending: return "Your report is still being delivered. Retry after the wait to check its status."
        case .idConflict: return "This report ID is already in use with different details. You can choose a new ID to submit a separate report."
        case .tooLarge: return "The report is too large. Shorten the description or turn off diagnostic logs."
        case .rateLimited: return "The reporting service is receiving too many requests. Try again after the wait."
        case .duplicate: return "An identical report was recently submitted or is still being delivered."
        case .deliveryFailed: return "The reporting service couldn’t deliver your report. Try again after the wait."
        case .unavailable: return "The reporting service is temporarily unavailable. Try again later."
        case .unsupportedMediaType: return "The reporting service rejected the report format. You can copy the report and post it to public GitHub Issues."
        case .invalidResponse: return "The reporting service returned an unexpected response. Try again later."
        case .network: return "Bifrost couldn’t reach the reporting service. Check your connection and try again."
        case .cancelled: return "Submission cancelled. You can retry with the same report ID."
        case .retryWindowExpired: return "The previous delivery outcome is unknown and the 23-hour retry window has ended. Use the options below."
        }
    }
}

enum IssueProofOfWork {
    static func hasLeadingZeroBits<D: Collection>(_ bytes: D, difficulty: Int) -> Bool where D.Element == UInt8 {
        guard (0...24).contains(difficulty) else { return false }
        let wholeBytes = difficulty / 8
        let remainingBits = difficulty % 8
        let prefix = bytes.prefix(wholeBytes)
        guard prefix.count == wholeBytes, prefix.allSatisfy({ $0 == 0 }) else { return false }
        if remainingBits == 0 { return true }
        return bytes.dropFirst(wholeBytes).first.map { $0 >> (8 - remainingBits) == 0 } ?? false
    }

    static func solve(token: String, difficulty: Int, withinDeadline: @escaping @Sendable () -> Bool) async throws -> String? {
        guard (0...24).contains(difficulty) else { throw IssueIntakeError.invalidResponse }
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) { () throws -> String? in
            var prefix = SHA256()
            prefix.update(data: Data((token + ":").utf8))
            var candidate = 0
            while true {
                if candidate.isMultiple(of: 1024) {
                    try Task.checkCancellation()
                    guard withinDeadline() else { return nil }
                }
                let nonce = String(candidate)
                if difficulty == 0 { return nonce }
                var hash = prefix
                hash.update(data: Data(nonce.utf8))
                let matches = hash.finalize().withUnsafeBytes { hasLeadingZeroBits($0, difficulty: difficulty) }
                if matches { return nonce }
                candidate += 1
            }
        }
        return try await withTaskCancellationHandler {
            let nonce = try await worker.value
            try Task.checkCancellation()
            return nonce
        } onCancel: {
            worker.cancel()
        }
    }
}

struct IssueIntakeClient {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private static let baseURL = URL(string: "https://issue-intake.firefungames.workers.dev")!
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 35
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private struct Challenge: Decodable {
        let token: String
        let difficulty: Int
        let expiresAt: String
    }

    private struct Reply: Decodable {
        let ok: Bool
        let reportId: String?
        let duplicate: Bool?
        let error: String?
        let retryAfterSeconds: Int?
    }

    private let transport: Transport
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { .now }, transport: @escaping Transport = { request in
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw IssueIntakeError.invalidResponse }
        return (data, http)
    }) {
        self.transport = transport
        self.now = now
    }

    func submit(_ details: IssueReportDetails, reportID: UUID, retryDeadline: Date) async throws {
        var refreshedExpiredChallenge = false
        var retriedInvalidChallenge = false
        let clock = ContinuousClock()

        while true {
            try Task.checkCancellation()
            guard now() < retryDeadline else { throw IssueIntakeError.retryWindowExpired }
            let challengeRequest = URLRequest(url: Self.baseURL.appendingPathComponent("v1/challenge"),
                                              cachePolicy: .reloadIgnoringLocalCacheData)
            let (challengeData, challengeResponse) = try await send(challengeRequest)
            let receivedAt = clock.now
            guard challengeResponse.statusCode == 200 else {
                throw failure(challengeResponse, data: challengeData)
            }
            guard let challenge = try? JSONDecoder().decode(Challenge.self, from: challengeData),
                  !challenge.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (0...24).contains(challenge.difficulty),
                  let expiry = Self.isoDate(challenge.expiresAt) else { throw IssueIntakeError.invalidResponse }

            // Estimate lifetime on the server's clock, then measure elapsed time locally.
            // Leave time for Date rounding and network transit. Without a Date header,
            // use 4m30s of the five-minute lifetime.
            let serverDate = challengeResponse.value(forHTTPHeaderField: "Date").flatMap(Self.httpDate)
            let lifetime = serverDate.map { expiry.timeIntervalSince($0) - 5 } ?? 270
            let challengeDeadline = receivedAt.advanced(by: .seconds(lifetime))
            let nonce = try await IssueProofOfWork.solve(token: challenge.token, difficulty: challenge.difficulty) { [now] in
                clock.now < challengeDeadline && now() < retryDeadline
            }
            try Task.checkCancellation()
            guard now() < retryDeadline else { throw IssueIntakeError.retryWindowExpired }
            guard let nonce, clock.now < challengeDeadline else {
                guard !refreshedExpiredChallenge else { throw IssueIntakeError.invalidChallenge }
                refreshedExpiredChallenge = true
                continue
            }

            var request = URLRequest(url: Self.baseURL.appendingPathComponent("v1/reports"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try details.body(reportID: reportID, token: challenge.token, nonce: nonce)
            let (data, response) = try await send(request)
            switch response.statusCode {
            case 200, 201:
                guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
                      reply.ok, reply.reportId?.lowercased() == reportID.uuidString.lowercased(),
                      response.statusCode == 201 || reply.duplicate == true else { throw IssueIntakeError.invalidResponse }
                return
            default:
                let error = failure(response, data: data)
                if error == .invalidChallenge, !retriedInvalidChallenge {
                    retriedInvalidChallenge = true
                    continue
                }
                throw error
            }
        }
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            try Task.checkCancellation()
            return try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as IssueIntakeError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw IssueIntakeError.network
        }
    }

    private func failure(_ response: HTTPURLResponse, data: Data) -> IssueIntakeError {
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        let receivedAt = now()
        let retry = Self.retryDate(header: response.value(forHTTPHeaderField: "Retry-After"),
                                   seconds: reply?.retryAfterSeconds, now: receivedAt)
        switch (response.statusCode, reply?.error) {
        case (400, "invalid_challenge"): return .invalidChallenge
        case (400, _):
            return .invalidDetails("The service couldn’t accept these details. Check the fields and try again.")
        case (409, "report_pending"): return .pending(retry ?? receivedAt.addingTimeInterval(30))
        case (409, "report_id_conflict"): return .idConflict
        case (413, _): return .tooLarge
        case (415, _): return .unsupportedMediaType
        case (429, "duplicate_report"): return .duplicate
        case (429, _): return .rateLimited(retry ?? receivedAt.addingTimeInterval(60))
        case (502, _): return .deliveryFailed(retry ?? receivedAt.addingTimeInterval(30))
        case (503, _): return .unavailable(retry)
        default: return .invalidResponse
        }
    }

    private static func isoDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions.remove(.withFractionalSeconds)
        return formatter.date(from: text)
    }

    private static func retryDate(header: String?, seconds: Int?, now: Date) -> Date? {
        if let header {
            let value = header.trimmingCharacters(in: .whitespaces)
            if let delay = Int(value), delay >= 0 { return now.addingTimeInterval(TimeInterval(delay)) }
            if let date = httpDate(value) { return max(now, date) }
        }
        return seconds.flatMap { $0 >= 0 ? now.addingTimeInterval(TimeInterval($0)) : nil }
    }

    private static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value)
    }
}
