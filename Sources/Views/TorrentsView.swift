import SwiftUI
import UniformTypeIdentifiers

struct TorrentsView: View {
    @ObservedObject var manager = TorrentManager.shared
    @State private var showAddMagnet = false
    @State private var showFileImporter = false
    @State private var selectedTorrentID: UUID?
    @State private var alertMessage: String?

    private static var torrentContentType: UTType {
        UTType(filenameExtension: "torrent") ?? .data
    }

    var body: some View {
        NavigationStack {
            Group {
                if manager.items.isEmpty {
                    ContentUnavailableViewCompat(
                        title: "No Torrents Yet",
                        subtitle: "Tap + to paste a magnet:? link or import a .torrent file. Supports file selection, sequential streaming, and IPv4/IPv6 trackers.",
                        systemImage: "arrow.triangle.2.circlepath.circle"
                    )
                } else {
                    List {
                        ForEach(manager.items) { item in
                            TorrentRowView(
                                item: item,
                                onPause: { manager.pause(item.id) },
                                onResume: { manager.resume(item.id) },
                                onInspect: { selectedTorrentID = item.id }
                            )
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    manager.delete(item.id, deleteFiles: true)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Torrents")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showAddMagnet = true
                        } label: {
                            Label("Add Magnet Link", systemImage: "link.badge.plus")
                        }

                        Button {
                            showFileImporter = true
                        } label: {
                            Label("Import .torrent File", systemImage: "doc.badge.plus")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
            }
            .sheet(isPresented: $showAddMagnet) {
                AddMagnetSheet { uri, sequential in
                    do {
                        try manager.addMagnet(uri, sequential: sequential)
                    } catch {
                        alertMessage = error.localizedDescription
                    }
                }
            }
            .sheet(item: Binding(
                get: { selectedTorrentID.flatMap { id in manager.items.first(where: { $0.id == id }) } },
                set: { selectedTorrentID = $0?.id }
            )) { torrent in
                TorrentDetailSheet(torrentID: torrent.id)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [Self.torrentContentType, .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        do {
                            try manager.addTorrentFile(url: url)
                        } catch {
                            alertMessage = error.localizedDescription
                        }
                    }
                case .failure(let error):
                    alertMessage = error.localizedDescription
                }
            }
            .alert("Torrent Error", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }
}

private struct TorrentRowView: View {
    let item: TorrentTaskItem
    let onPause: () -> Void
    let onResume: () -> Void
    let onInspect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        statusBadge
                        if item.sequentialDownload {
                            Text("SEQUENTIAL")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.purple.opacity(0.2))
                                .foregroundStyle(.purple)
                                .clipShape(Capsule())
                        }
                        if item.metadata != nil {
                            Text("\(item.completedRequiredPieces)/\(item.totalRequiredPieces) pcs")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                HStack(spacing: 10) {
                    Button(action: onInspect) {
                        Image(systemName: "checklist")
                            .font(.body)
                            .foregroundStyle(.cyan)
                    }
                    .buttonStyle(.plain)

                    if item.status == .downloading || item.status == .findingPeers || item.status == .fetchingMetadata {
                        Button(action: onPause) {
                            Image(systemName: "pause.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                    } else if item.status != .completed {
                        Button(action: onResume) {
                            Image(systemName: "play.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.cyan)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            ProgressView(value: item.progress)
                .tint(item.status == .completed ? .green : .cyan)

            HStack {
                Text("\(Formatters.bytes(item.downloadedBytes)) / \(Formatters.bytes(item.totalSelectedBytes))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Spacer()

                if item.status == .downloading {
                    Text("\(Formatters.speed(item.speedBytesPerSec)) • \(item.connectedPeers) peers")
                        .font(.caption2.bold())
                        .foregroundStyle(.cyan)
                } else if item.seeders > 0 || item.leechers > 0 {
                    Text("S:\(item.seeders) L:\(item.leechers)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let errorMessage = item.errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    private var statusBadge: some View {
        let (label, color): (String, Color) = {
            switch item.status {
            case .fetchingMetadata: return ("METADATA", .yellow)
            case .findingPeers: return ("PEERS", .blue)
            case .downloading: return ("DOWNLOADING", .cyan)
            case .paused: return ("PAUSED", .orange)
            case .completed: return ("COMPLETED", .green)
            case .failed: return ("FAILED", .red)
            }
        }()

        return Text(label)
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}

private struct AddMagnetSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var magnetURI = ""
    @State private var sequential = false
    let onAdd: (String, Bool) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Magnet URI") {
                    TextEditor(text: $magnetURI)
                        .font(.caption.monospaced())
                        .frame(minHeight: 110)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        if let clip = UIPasteboard.general.string {
                            magnetURI = clip
                        }
                    } label: {
                        Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                    }
                }

                Section {
                    Toggle("Sequential Download (Preview Media Early)", isOn: $sequential)
                } footer: {
                    Text("Downloads pieces in order from start to end so video files can be previewed sooner.")
                }
            }
            .navigationTitle("Add Magnet Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(magnetURI, sequential)
                        dismiss()
                    }
                    .disabled(!magnetURI.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("magnet:?"))
                }
            }
        }
    }
}

private struct TorrentDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var manager = TorrentManager.shared
    let torrentID: UUID

    private var item: TorrentTaskItem? {
        manager.items.first(where: { $0.id == torrentID })
    }

    var body: some View {
        NavigationStack {
            if let item {
                Form {
                    Section("Overview") {
                        Text(item.name)
                            .font(.subheadline.weight(.semibold))
                        HStack {
                            Text("Info Hash")
                            Spacer()
                            Text(String(item.infoHashHex.prefix(16)) + "...")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Toggle("Sequential Download", isOn: Binding(
                            get: { item.sequentialDownload },
                            set: { manager.setSequential(torrentID: item.id, enabled: $0) }
                        ))
                    }

                    if let meta = item.metadata {
                        Section("Files (\(item.selectedFileIDs.count)/\(meta.files.count) Selected)") {
                            ForEach(meta.files) { file in
                                let isSelected = item.selectedFileIDs.contains(file.id)
                                Button {
                                    manager.toggleFileSelection(torrentID: item.id, fileID: file.id)
                                } label: {
                                    HStack {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isSelected ? .cyan : .secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text((file.relativePath as NSString).lastPathComponent)
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(Formatters.bytes(file.length))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }

                        if !meta.trackers.isEmpty {
                            Section("Trackers (\(meta.trackers.count))") {
                                ForEach(meta.trackers.prefix(8), id: \.absoluteString) { tracker in
                                    Text(tracker.absoluteString)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
                .navigationTitle("Torrent Details")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            } else {
                Text("Torrent removed.")
            }
        }
    }
}
