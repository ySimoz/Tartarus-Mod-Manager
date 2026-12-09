import AppKit
import SwiftUI

struct AppUpdateSheet: View {
    @Bindable var store: AppStore
    let update: AppUpdateRelease
    @State private var showFullNotes = false

    private var targetStatus: AppUpdateInstallTargetStatus {
        store.appUpdateTargetStatus
    }

    private var versionMetaLine: String {
        let base = "v\(TartarusTheme.appVersion) → v\(update.version)"
        guard update.assetSize > 0 else { return base }
        let formattedSize = ByteCountFormatter.string(fromByteCount: update.assetSize, countStyle: .file)
        return "\(base) · \(formattedSize)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Update available")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)

                Text(versionMetaLine)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            changelogCard

            if store.isInstallingAppUpdate {
                progressCard
            }

            if store.isGameRunning && !store.isInstallingAppUpdate {
                noticeCard(
                    message: "Stop Hades II before installing the update.",
                    tint: .secondary
                )
            }

            if !targetStatus.canAutoInstall, let warning = targetStatus.message {
                noticeCard(
                    message: warning,
                    tint: .secondary
                )
            }

            if let error = store.appUpdateError {
                noticeCard(
                    message: error,
                    tint: TartarusTheme.softDanger
                )
            }

            HStack(spacing: 12) {
                Button("Release page") {
                    NSWorkspace.shared.open(update.releasePageURL)
                }

                Spacer()

                Button("Cancel") {
                    if store.isInstallingAppUpdate {
                        store.cancelAppUpdate()
                    } else {
                        store.dismissAppUpdateSheet()
                    }
                }
                .disabled(store.isInstallingAppUpdate && !store.canCancelAppUpdate)
                .keyboardShortcut(.cancelAction)

                if targetStatus.canAutoInstall {
                    Button(store.isInstallingAppUpdate ? "Updating..." : "Update") {
                        Task { await store.installAvailableAppUpdate() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TartarusTheme.accent)
                    .disabled(store.isInstallingAppUpdate || store.isGameRunning)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Download on GitHub") {
                        NSWorkspace.shared.open(update.releasePageURL)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TartarusTheme.accent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled(store.isInstallingAppUpdate)
    }

    private var changelogCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("What's new")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                if update.notes.isTruncated {
                    Button(showFullNotes ? "Show summary" : "Show full notes") {
                        showFullNotes.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TartarusTheme.accent)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Rectangle()
                .fill(TartarusTheme.hairline)
                .frame(height: 1)

            ScrollView {
                MarkdownDocumentView(
                    markdown: showFullNotes ? update.notes.fullMarkdown : update.notes.compactMarkdown
                )
                .padding(16)
            }
            .frame(minHeight: 120, maxHeight: 260)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(TartarusTheme.controlFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(TartarusTheme.hairline, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(phaseLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                if case let .downloading(progress?) = store.appUpdateInstallPhase {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if case let .downloading(progress?) = store.appUpdateInstallPhase {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(TartarusTheme.accent)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(TartarusTheme.accent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(TartarusTheme.controlFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(TartarusTheme.hairline, lineWidth: 1)
        )
    }

    private var phaseLabel: String {
        switch store.appUpdateInstallPhase {
        case .idle:
            return ""
        case .downloading:
            return "Downloading update..."
        case .verifying:
            return "Verifying package..."
        case .extracting:
            return "Preparing update..."
        case .relaunching:
            return "Relaunching..."
        }
    }

    private func noticeCard(message: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .frame(width: 16, height: 16)
                .foregroundStyle(tint)

            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(TartarusTheme.controlFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(TartarusTheme.hairline, lineWidth: 1)
        )
    }
}
