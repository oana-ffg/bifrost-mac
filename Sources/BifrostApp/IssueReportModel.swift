import Combine
import Foundation

struct IssueReportAttempts {
    enum Outcome: Equatable {
        case submitted
        case failed(IssueIntakeError)
    }

    struct Attempt {
        let id: UUID
        let deadline: Date
        var outcome: Outcome?
    }

    private var attempts: [Data: Attempt] = [:]
    private(set) var rateLimit: Date?
    private(set) var nextID = UUID()

    subscript(identity: Data?) -> Attempt? {
        identity.flatMap { attempts[$0] }
    }

    mutating func begin(_ identity: Data, now: Date) -> Attempt {
        if let attempt = attempts[identity] { return attempt }
        let attempt = Attempt(id: nextID, deadline: now.addingTimeInterval(23 * 60 * 60))
        nextID = UUID()
        attempts[identity] = attempt
        return attempt
    }

    mutating func record(_ outcome: Outcome, for identity: Data) {
        attempts[identity]?.outcome = outcome
        if case .failed(.rateLimited(let date)) = outcome {
            rateLimit = max(rateLimit ?? date, date)
        }
    }

    mutating func allowSeparateReport(for identity: Data?) {
        guard let identity, attempts[identity]?.outcome == .failed(.idConflict) else { return }
        attempts.removeValue(forKey: identity)
    }

    func retryDate(for attempt: Attempt?) -> Date? {
        guard case .failed(let error) = attempt?.outcome, let date = error.retryDate else { return rateLimit }
        return max(date, rateLimit ?? date)
    }
}

@MainActor
final class IssueReportModel: ObservableObject {
    @Published var draft = IssueReportDraft() {
        didSet { formError = nil }
    }
    @Published private(set) var attempts = IssueReportAttempts()
    @Published private(set) var isSubmitting = false
    @Published private(set) var formError: String?

    private let client: IssueIntakeClient
    private let diagnostics: () -> String
    private var submission: Task<Void, Never>?
    private var identity: Data? {
        guard let details = try? draft.validated(appVersion: appVersion, os: os) else { return nil }
        return try? details.identity()
    }

    let appVersion: String
    let os: String

    init(appVersion: String, os: String, client: IssueIntakeClient = IssueIntakeClient(), diagnostics: @escaping () -> String) {
        self.appVersion = appVersion
        self.os = os
        self.client = client
        self.diagnostics = diagnostics
    }

    var attempt: IssueReportAttempts.Attempt? { attempts[identity] }

    func setDiagnostics(_ enabled: Bool) {
        draft.setDiagnostics(enabled, preview: diagnostics)
    }

    func copiedReport() -> String {
        draft.copiedReport(appVersion: appVersion, os: os, reportID: attempt?.id ?? attempts.nextID)
    }

    func startNewReport() {
        draft = IssueReportDraft()
    }

    func allowSeparateReport() {
        attempts.allowSeparateReport(for: identity)
    }

    func submit() {
        guard !isSubmitting else { return }
        do {
            let details = try draft.validated(appVersion: appVersion, os: os)
            let identity = try details.identity()
            let now = Date.now
            let previous = attempts[identity]
            guard previous?.outcome != .submitted, previous?.outcome != .failed(.idConflict),
                  attempts.retryDate(for: previous).map({ $0 <= now }) ?? true else { return }
            if let previous, now >= previous.deadline { throw IssueIntakeError.retryWindowExpired }

            let attempt = attempts.begin(identity, now: now)
            formError = nil
            isSubmitting = true
            submission = Task {
                let outcome: IssueReportAttempts.Outcome
                do {
                    try await client.submit(details, reportID: attempt.id, retryDeadline: attempt.deadline)
                    outcome = .submitted
                } catch is CancellationError {
                    outcome = .failed(.cancelled)
                } catch let error as IssueIntakeError {
                    outcome = .failed(error)
                } catch {
                    outcome = .failed(.invalidResponse)
                }
                attempts.record(outcome, for: identity)
                isSubmitting = false
                submission = nil
            }
        } catch {
            formError = error.localizedDescription
        }
    }

    func cancel() {
        submission?.cancel()
    }
}
