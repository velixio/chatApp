#if os(macOS)
import SwiftUI

/// The "Update available" row: what the updater is doing, and the click that downloads and opens the new version.
struct UpdateRow: View {
    let updater: MacUpdater

    var body: some View {
        switch updater.state {
        case .none:
            EmptyView()
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 4) {
                Text("Downloading update")
                    .font(.subheadline)
                ProgressView(value: fraction)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Downloading update")
            .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
            .accessibilityIdentifier("update.available")
        case .updating:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Updating…")
                    .font(.subheadline)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Updating…")
            .accessibilityIdentifier("update.available")
        case .ready where !updater.opened && updater.canSelfUpdate:
            Button { updater.updateAndRelaunch() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(AppColor.accent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Update and Relaunch")
                            .font(.subheadline)
                        if let version = updater.version {
                            Text("Version \(version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Install the new version and reopen the app")
            .accessibilityLabel("Update and Relaunch")
            .accessibilityHint("Installs the new version and reopens the app")
            .accessibilityIdentifier("update.available")
        case .ready where updater.isTranslocated && !updater.opened:
            VStack(alignment: .leading, spacing: 4) {
                Text("Move \(AppBrand.name) to Applications to update automatically.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open the update") { updater.install() }
                    .buttonStyle(.link)
                    .font(.subheadline)
            }
            .accessibilityIdentifier("update.available")
        case .ready where updater.opened:
            // The app could not replace itself here, so the person finishes the install.
            VStack(alignment: .leading, spacing: 4) {
                Text(updater.autoFailed
                     ? "Couldn't update automatically. Drag \(AppBrand.name) to Applications to finish."
                     : "The new version is open. Drag \(AppBrand.name) to Applications to finish.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // The disk image may have been closed: it can be opened again without a restart.
                Button("Open again") { updater.install() }
                    .buttonStyle(.link)
                    .font(.subheadline)
                    .accessibilityLabel("Open again")
                    .accessibilityIdentifier("update.openagain")
            }
            .accessibilityIdentifier("update.available")
        case .available, .ready, .failed:
            Button { updater.install() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(AppColor.accent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(updater.state == .failed ? "Couldn't download the update. Try again." : "Update available")
                            .font(.subheadline)
                        if let version = updater.version, updater.state != .failed {
                            Text("Version \(version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Download the new version")
            .accessibilityLabel(updater.state == .failed ? "Couldn't download the update. Try again."
                                : "Update available, version \(updater.version ?? "")")
            .accessibilityHint("Downloads the new version and opens it")
            .accessibilityIdentifier("update.available")
        }
    }
}

/// The strip at the bottom of the Mac list column; it takes no room when there is no update.
struct UpdateBanner: View {
    let updater: MacUpdater

    var body: some View {
        if updater.state != .none {
            VStack(spacing: 0) {
                Divider()
                UpdateRow(updater: updater)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            .motion(Motion.standard, value: updater.state)
        }
    }
}

/// Settings > Help > About: the check button, its result, and the update row when there is one.
struct UpdateSettingsRows: View {
    let updater: MacUpdater

    var body: some View {
        if updater.state != .none {
            UpdateRow(updater: updater)
        }
        Button {
            Task { await updater.check(userAsked: true) }
        } label: {
            HStack {
                Text("Check for updates")
                Spacer()
                if updater.isChecking { ProgressView().controlSize(.small) }
            }
        }
        .disabled(updater.isChecking)
        .accessibilityIdentifier("update.check")
        switch updater.notice {
        case .upToDate:
            Text("\(AppBrand.name) is up to date.")
                .font(.footnote).foregroundStyle(.secondary)
        case .checkFailed:
            Text("Couldn't check for updates.")
                .font(.footnote).foregroundStyle(.secondary)
        case nil:
            EmptyView()
        }
    }
}
#endif
