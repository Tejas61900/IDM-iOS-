import SwiftUI

enum DownloadFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case active = "Active"
    case completed = "Completed"

    var id: String { rawValue }
}

struct DownloadsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var manager = DownloadManager.shared
    @ObservedObject var settings = AppSettings.shared

    @State private var filter: DownloadFilter = .all
    @State private var showAddSheet = false
    @State private var prefillURL: String = ""
    @State private var detectedClipboardURL: String?
    @State private var lastDismissedClipboardURL: String?
    @State private var refreshTargetItem: DownloadItem?

    private var filteredItems: [DownloadItem] {
        switch filter {
        case .all:
            return manager.items
        case .active:
            return manager.items.filter { $0.status != .completed }
        case .completed:
            return manager.items.filter { $0.status == .completed }
        }
    }

    private var totalActiveSpeed: Double {
        manager.items
            .filter { $0.status == .downloading }
            .reduce(0) { $0 + $1.speedBytesPerSec }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let clipURL = detectedClipboardURL {
                    clipboardBanner(clipURL)
                }

                Picker("Filter", selection: $filter) {
                    ForEach(DownloadFilter.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if totalActiveSpeed > 0 {
                    HStack {
                        Label("Total Speed", systemImage: "bolt.fill")
                            .font(.caption.bold())
                            .foregroundStyle(.cyan)
                        Spacer()
                        Text(Formatters.speed(totalActiveSpeed))
                            .font(.caption.monospacedDigit().bold())
                            .foregroundStyle(.cyan)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.cyan.opacity(0.1))
                }

                if filteredItems.isEmpty {
                    Spacer()
                    ContentUnavailableViewCompat(
                        title: "No Downloads",
                        subtitle: "Tap + to paste a link or batch queue, or use the Browser tab to capture media automatically.",
                        systemImage: "arrow.down.circle"
                    )
                    Spacer()
                } else {
                    List {
                        ForEach(filteredItems) { item in
                            DownloadRowView(item: item) {
                                refreshTargetItem = item
                            }
                            .contextMenu {
                                if item.status != .completed && item.kind == .http {
                                    Button {
                                        refreshTargetItem = item
                                    } label: {
                                        Label("Refresh Download Link", systemImage: "arrow.triangle.2.circlepath")
                                    }
                                }
                                Button(role: .destructive) {
                                    manager.delete(item.id, deleteLocalFile: true)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    manager.delete(item.id, deleteLocalFile: true)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("IDM iOS")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button("Pause All", systemImage: "pause.circle") {
                            manager.pauseAll()
                        }
                        Button("Clear Completed", systemImage: "checkmark.circle") {
                            manager.clearCompleted()
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        prefillURL = ""
                        showAddSheet = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                AddDownloadSheet(initialURL: prefillURL)
            }
            .sheet(item: $refreshTargetItem) { item in
                RefreshLinkSheet(item: item)
            }
            .onAppear {
                checkClipboardForURL()
            }
            .onChange(of: scenePhase) { newPhase in
                if newPhase == .active {
                    checkClipboardForURL()
                }
            }
        }
    }

    private func clipboardBanner(_ urlStr: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "link.circle.fill")
                .font(.title3)
                .foregroundStyle(.cyan)

            VStack(alignment: .leading, spacing: 2) {
                Text("Link in Clipboard")
                    .font(.caption.bold())
                Text(urlStr)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("Download") {
                prefillURL = urlStr
                lastDismissedClipboardURL = urlStr
                detectedClipboardURL = nil
                showAddSheet = true
            }
            .font(.caption.bold())
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .foregroundStyle(.black)

            Button {
                lastDismissedClipboardURL = urlStr
                detectedClipboardURL = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.cyan.opacity(0.14))
    }

    private func checkClipboardForURL() {
        guard settings.clipboardAutoDetect else {
            detectedClipboardURL = nil
            return
        }
        guard UIPasteboard.general.hasURLs || UIPasteboard.general.hasStrings,
              let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            return
        }
        guard raw != lastDismissedClipboardURL else { return }
        detectedClipboardURL = raw
    }
}

struct DownloadRowView: View {
    let item: DownloadItem
    var onRequestRefreshLink: () -> Void
    @ObservedObject private var manager = DownloadManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.filename)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        statusBadge
                        if item.kind == .hls {
                            Text("HLS \(item.hlsCompletedSegments)/\(max(1, item.hlsTotalSegments))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else if item.supportsRange {
                            Text("\(item.chunks.count)T")
                                .font(.caption2.bold())
                                .foregroundStyle(.cyan)
                        }
                        Spacer()
                        if item.status == .downloading {
                            Text(Formatters.speed(item.speedBytesPerSec))
                                .font(.caption.monospacedDigit().bold())
                                .foregroundStyle(.cyan)
                        } else if item.status == .merging {
                            Text("\(Int((item.mergeProgress ?? 0) * 100))%")
                                .font(.caption.monospacedDigit().bold())
                                .foregroundStyle(.purple)
                        }
                    }
                }

                actionButton
            }

            if item.status != .completed {
                ProgressView(value: item.progress)
                    .tint(progressTint)

                if item.kind == .http && item.chunks.count > 1 && item.status == .downloading {
                    HStack(spacing: item.chunks.count > 16 ? 1 : 2) {
                        ForEach(item.chunks) { chunk in
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(Color.secondary.opacity(0.2))
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(chunk.isCompleted ? Color.green : Color.cyan)
                                        .frame(width: geo.size.width * chunk.fraction)
                                }
                            }
                            .frame(height: 5)
                        }
                    }
                }
            }

            HStack {
                if item.totalBytes > 0 {
                    Text("\(Formatters.bytes(item.downloadedBytes)) / \(Formatters.bytes(item.totalBytes))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text(Formatters.bytes(item.downloadedBytes))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if item.status == .downloading, let eta = item.etaSeconds {
                    Text("ETA \(Formatters.eta(eta))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if item.status == .merging {
                    Text("Finalizing file...")
                        .font(.caption2)
                        .foregroundStyle(.purple)
                } else if item.status == .awaitingRefresh {
                    Button("Refresh Link") {
                        onRequestRefreshLink()
                    }
                    .font(.caption2.bold())
                    .foregroundStyle(.orange)
                    .buttonStyle(.plain)
                } else if let err = item.errorMessage, (item.status == .failed || item.status == .paused) {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(item.status == .failed ? .red : .yellow)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var progressTint: Color {
        switch item.status {
        case .failed: return .red
        case .merging: return .purple
        case .awaitingRefresh: return .orange
        default: return .cyan
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        let (label, color): (String, Color) = {
            switch item.status {
            case .queued: return ("Queued", .secondary)
            case .probing: return ("Probing", .orange)
            case .downloading: return ("Downloading", .cyan)
            case .merging: return ("Merging", .purple)
            case .paused: return ("Paused", .yellow)
            case .awaitingRefresh: return ("Link Expired", .orange)
            case .completed: return ("Completed", .green)
            case .failed: return ("Failed", .red)
            }
        }()

        Text(label.uppercased())
            .font(.system(size: 10, weight: .bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    @ViewBuilder
    private var actionButton: some View {
        switch item.status {
        case .downloading, .probing, .queued:
            Button {
                manager.pause(item.id)
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
        case .paused, .failed:
            Button {
                manager.resume(item.id)
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.cyan)
            }
            .buttonStyle(.plain)
        case .awaitingRefresh:
            Button {
                onRequestRefreshLink()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
        case .merging:
            ProgressView()
                .controlSize(.small)
        }
    }
}

struct RefreshLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    let item: DownloadItem

    @State private var newURLString: String = ""
    @State private var newReferer: String = ""
    @State private var isVerifying = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Preserve Downloaded Progress") {
                    Text(item.filename)
                        .font(.subheadline.weight(.semibold))
                    if item.totalBytes > 0 {
                        Text("Already downloaded: \(Formatters.bytes(item.downloadedBytes)) / \(Formatters.bytes(item.totalBytes))")
                            .font(.caption)
                            .foregroundStyle(.cyan)
                    }
                    Text("Paste a fresh download URL for the same file. IDM iOS verifies the file size with GET Range before resuming from your saved chunks.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("New Download URL") {
                    TextField("https://...", text: $newURLString)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    Button {
                        if let paste = UIPasteboard.general.string {
                            newURLString = paste.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                    }

                    TextField("Referer (optional)", text: $newReferer)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Refresh Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isVerifying ? "Verifying..." : "Verify & Resume") {
                        applyRefresh()
                    }
                    .bold()
                    .disabled(isVerifying)
                }
            }
        }
    }

    private func applyRefresh() {
        let trimmed = newURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            errorMessage = "Please enter a valid http:// or https:// URL."
            return
        }
        isVerifying = true
        errorMessage = nil
        let ref = newReferer.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let result = await DownloadManager.shared.refreshURL(
                for: item.id,
                newURL: url,
                referer: ref.isEmpty ? nil : ref
            )
            isVerifying = false
            switch result {
            case .success:
                dismiss()
            case .failure(let err):
                errorMessage = err.localizedDescription
            }
        }
    }
}
