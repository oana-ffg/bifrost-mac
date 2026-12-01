import AppKit
import SwiftUI

@MainActor
final class IssueReportWindow: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let model: IssueReportModel

    init(model: IssueReportModel) {
        self.model = model
        window = NSWindow(contentViewController: NSHostingController(rootView: IssueReportForm(model: model)))
        super.init()
        window.title = "Report Issue"
        window.styleMask = [.titled, .closable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 620, height: 630))
        window.contentMinSize = NSSize(width: 570, height: 480)
        window.delegate = self
        window.center()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        model.cancel()
    }
}

private struct IssueReportForm: View {
    private static let issuesURL = URL(string: "https://github.com/oana-ffg/bifrost-mac/issues")!

    @ObservedObject var model: IssueReportModel

    var body: some View {
        let attempt = model.attempt
        let submitted = attempt?.outcome == .submitted
        let retry = model.attempts.retryDate(for: attempt)

        VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    field("Summary (optional)") {
                        TextField("Summary", text: $model.draft.summary)
                            .accessibilityLabel("Summary (optional)")
                    }
                    field("Description (required)") {
                        TextEditor(text: $model.draft.message)
                            .accessibilityLabel("Description (required)")
                            .border(Color.secondary.opacity(0.35))
                            .frame(minHeight: 125)
                    }
                    field("Reply email (optional)") {
                        TextField("Reply email", text: $model.draft.replyTo)
                            .accessibilityLabel("Reply email (optional)")
                            .textContentType(.emailAddress)
                    }
                    Toggle("Include diagnostic logs", isOn: Binding(
                        get: { model.draft.includeLogs }, set: model.setDiagnostics
                    ))
                    Text("Reports include the Bifrost and macOS versions even when logs are off.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let preview = model.draft.diagnostics {
                        GroupBox("Diagnostics preview") {
                            ScrollView([.vertical, .horizontal]) {
                                Text(verbatim: preview)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(height: 130)
                        }
                    }
                }
                .disabled(model.isSubmitting || submitted)
                .padding(1)
            }

            // Refresh only when the retry state can change while the window is open.
            let now = Date.now
            let updates = [retry, attempt?.deadline].compactMap { $0 }.filter { $0 > now }.sorted()
            TimelineView(.explicit([now] + updates)) { context in
                controls(attempt: attempt, retry: retry, now: max(context.date, Date.now))
            }
        }
        .padding(20)
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).fontWeight(.medium)
            content()
        }
    }

    private func controls(attempt: IssueReportAttempts.Attempt?, retry: Date?, now: Date) -> some View {
        let outcome = attempt?.outcome
        let offersNewReport = outcome?.offersNewReport == true
        let allowsRetry = outcome?.allowsRetry != false
        let expired = attempt.map { $0.deadline <= now } ?? false
        let conflict = outcome == .failed(.idConflict)
        let waiting = retry.map { $0 > now } ?? false

        return VStack(alignment: .leading, spacing: 8) {
            if model.isSubmitting {
                ProgressView("Submitting report…").controlSize(.small)
            } else if outcome == .submitted, let attempt {
                Text("Report submitted. ID: \(attempt.id.uuidString)")
                    .textSelection(.enabled)
            } else if expired, allowsRetry || conflict {
                status(IssueIntakeError.retryWindowExpired.localizedDescription)
            } else if let error = model.formError {
                status(error)
            } else if case .failed(let error) = outcome {
                status(error.localizedDescription)
            } else if waiting {
                Text("The reporting service is limiting requests.")
            }
            if waiting, allowsRetry, !expired, let retry {
                Text("Retry available \(retry.formatted(date: .abbreviated, time: .standard)).")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Copy Report") { copy(model.copiedReport()) }
                if let preview = model.draft.diagnostics {
                    Button("Copy Diagnostics") { copy(preview) }
                }
                Button("Open Public GitHub Issues") { NSWorkspace.shared.open(Self.issuesURL) }
            }
            Text("GitHub Issues are public.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                if model.isSubmitting {
                    Button("Cancel", action: model.cancel)
                } else if offersNewReport {
                    Button("New Report", action: model.startNewReport)
                } else if conflict && !expired {
                    Button("Use New Report ID", action: model.allowSeparateReport)
                } else {
                    Button(attempt == nil ? "Submit Report" : "Retry", action: model.submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!allowsRetry || waiting || expired)
                }
            }
        }
    }

    private func status(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
