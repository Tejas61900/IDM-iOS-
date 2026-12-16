import SwiftUI

enum DownloadFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case active = "Active"
    case completed = "Completed"

    var id: String { rawValue }
}

struct DownloadsView: View {
    @ObservedObject var manager = DownloadManager.shared
    @State private var filter: DownloadFilter = .all
    @State private var showAddSheet = false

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
                        subtitle: "Tap + to paste a download link, or use the Browser tab to capture videos automatically.",
                        systemImage: "arrow.down.circle"
                    )
                    Spacer()
                } else {
                    List {
                        ForEach(filteredItems) { item in
                            DownloadRowView(item: item)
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
                        showAddSheet = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                AddDownloadSheet()
            }
        }
    }
}

struct DownloadRowView: View {
    let item: DownloadItem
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
                        }
                    }
                }

                actionButton
            }

            if item.status != .completed {
                ProgressView(value: item.progress)
                    .tint(item.status == .failed ? .red : .cyan)

                // Per-thread segmented mini bars (crisp layout for up to 32 threads)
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
                } else if let err = item.errorMessage, item.status == .failed {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 6)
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
