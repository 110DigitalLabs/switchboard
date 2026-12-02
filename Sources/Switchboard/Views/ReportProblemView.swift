import AppKit
import SwiftUI

/// Help ▸ Report a Problem…: shows exactly what would be shared, then builds a
/// redacted bundle and opens a pre-filled GitHub issue. Nothing leaves the Mac
/// unless the person submits that issue.
struct ReportProblemView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var report = ProblemReport.gather()
    @State private var description = ""
    @State private var includeCrashes = true
    @State private var showsPreview = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What happened?").font(.headline)
            TextEditor(text: $description)
                .font(.body)
                .frame(minHeight: 90)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.separator))

            Text("Included").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Label("Switchboard \(report.environment.version), \(report.environment.system), \(report.environment.model)",
                      systemImage: "desktopcomputer")
                Label("\(report.events.count) timing, hang and memory records from the last \(ProblemReport.eventDays) days",
                      systemImage: "speedometer")
                if !report.diagnostics.isEmpty {
                    Label("\(report.diagnostics.count) macOS diagnostic report(s)", systemImage: "stethoscope")
                }
                if !report.crashes.isEmpty {
                    Toggle("\(report.crashes.count) crash report(s) from the last \(ProblemReport.reportDays) days",
                           isOn: $includeCrashes)
                }
            }
            .font(.callout)

            Text("Your username is removed from paths. No session contents, terminal output or file names from your projects are included. GitHub issues are public.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup("Show the issue text", isExpanded: $showsPreview) {
                ScrollView {
                    Text(report.summary(description: description))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 180)
            }

            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
            }

            HStack {
                Button("Save Bundle…") { saveOnly() }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Open GitHub Issue") { openIssue() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func bundle() -> URL? {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Switchboard Reports", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try report.writeBundle(description: description, includeCrashes: includeCrashes, to: directory)
        } catch {
            errorMessage = "Could not build the report: \(error.localizedDescription)"
            return nil
        }
    }

    private func openIssue() {
        guard let zip = bundle() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([zip])
        NSWorkspace.shared.open(report.issueURL(description: description, bundleName: zip.lastPathComponent))
        dismiss()
    }

    private func saveOnly() {
        guard let zip = bundle() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([zip])
    }
}

/// Replaces the Help menu, which had only a help book Switchboard does not have.
struct HelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Report a Problem…") { openWindow(id: ReportProblemView.windowID) }
        }
    }
}

extension ReportProblemView {
    static let windowID = "report-problem"
}
