import AppKit
import SwiftUI

struct ConsoleView: View {
    @Bindable var store: AppStore

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var errorCount: Int {
        store.errorLogCount
    }

    var body: some View {
        Group {
            if store.logs.isEmpty {
                Text("No log output")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(store.logs) { entry in
                                logRow(entry)
                                    .id(entry.id)
                            }
                        }
                        .padding(16)
                        .padding(.bottom, 112)
                    }
                    .onChange(of: store.logs.count) { _, _ in
                        if let lastID = store.logs.last?.id {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .navigationTitle("Console")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if errorCount > 0 {
                    Text(errorCount == 1 ? "1 error" : "\(errorCount) errors")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(TartarusTheme.softDanger)
                        .padding(.trailing, 4)
                }

                Button("Copy") {
                    let joined = store.logs
                        .map { "[\($0.stream.rawValue)] \($0.message)" }
                        .joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(joined, forType: .string)
                }
                .disabled(store.logs.isEmpty)

                Button("Clear") {
                    store.clearLogs()
                }
                .disabled(store.logs.isEmpty)
            }
        }
    }

    private func logRow(_ entry: LogEntry) -> some View {
        let severity = entry.severity

        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.timeFormatter.string(from: entry.timestamp))
                .font(.caption.monospaced())
                .monospacedDigit()
                .foregroundStyle(.tertiary)

            Text(entry.stream.rawValue)
                .font(.caption.monospaced())
                .foregroundStyle(streamLabelColor(entry.stream, severity: severity))
                .frame(width: 52, alignment: .leading)

            Text(entry.message)
                .font(.caption.monospaced())
                .foregroundStyle(messageColor(severity: severity))
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(severity == .error ? TartarusTheme.softDanger.opacity(0.12) : .clear)
        )
    }

    private func streamLabelColor(_ stream: LogEntry.Stream, severity: LogEntry.Severity) -> Color {
        switch severity {
        case .error: return TartarusTheme.softDanger
        case .warning: return .orange
        case .normal: return streamColor(stream)
        }
    }

    private func messageColor(severity: LogEntry.Severity) -> Color {
        switch severity {
        case .error: return TartarusTheme.softDanger
        case .warning: return .orange
        case .normal: return .primary
        }
    }

    private func streamColor(_ stream: LogEntry.Stream) -> Color {
        switch stream {
        case .loader: return TartarusTheme.accent
        case .stderr: return .secondary
        case .system: return .secondary
        case .stdout: return .primary
        }
    }
}
