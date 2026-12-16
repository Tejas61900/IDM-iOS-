import SwiftUI
import QuickLook

struct FilesLibraryView: View {
    @ObservedObject var manager = DownloadManager.shared
    @State private var files: [URL] = []
    @State private var previewURL: URL?
    @State private var shareURL: URL?

    var body: some View {
        NavigationStack {
            Group {
                if files.isEmpty {
                    ContentUnavailableViewCompat(
                        title: "No Downloaded Files",
                        subtitle: "Completed downloads appear here and are also accessible in Apple's Files app under On My iPhone → IDM iOS.",
                        systemImage: "folder"
                    )
                } else {
                    List {
                        ForEach(files, id: \.self) { url in
                            HStack(spacing: 12) {
                                Image(systemName: iconForFile(url))
                                    .font(.title2)
                                    .foregroundStyle(.cyan)
                                    .frame(width: 32)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(url.lastPathComponent)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(2)

                                    Text(fileSizeString(url))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Button {
                                    shareURL = url
                                } label: {
                                    Image(systemName: "square.and.arrow.up")
                                        .foregroundStyle(.cyan)
                                }
                                .buttonStyle(.plain)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                previewURL = url
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    try? FileManager.default.removeItem(at: url)
                                    reloadFiles()
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Files")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        reloadFiles()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .onAppear(perform: reloadFiles)
            .onChange(of: manager.items) { _ in
                reloadFiles()
            }
            .quickLookPreview($previewURL)
            .sheet(item: Binding(
                get: { shareURL.map { ShareItem(url: $0) } },
                set: { shareURL = $0?.url }
            )) { item in
                ShareSheet(activityItems: [item.url])
            }
        }
    }

    private func reloadFiles() {
        files = manager.localFiles()
    }

    private func fileSizeString(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Formatters.bytes(Int64(size))
    }

    private func iconForFile(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp4", "mov", "m4v", "mkv", "ts", "webm": return "film"
        case "mp3", "m4a", "aac", "flac", "wav": return "music.note"
        case "zip", "rar", "7z", "tar", "gz": return "archivebox"
        case "pdf": return "doc.richtext"
        case "jpg", "jpeg", "png", "webp": return "photo"
        default: return "doc"
        }
    }
}

private struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
