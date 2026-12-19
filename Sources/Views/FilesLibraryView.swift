import SwiftUI
import QuickLook

struct FilesLibraryView: View {
    @ObservedObject var manager = DownloadManager.shared
    @State private var selectedCategory: FileCategory? = nil
    @State private var files: [URL] = []
    @State private var previewURL: URL?
    @State private var shareURL: URL?
    @State private var checksumURL: URL?
    @State private var extractURL: URL?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                categoryFilterBar

                if files.isEmpty {
                    Spacer()
                    ContentUnavailableViewCompat(
                        title: selectedCategory == nil ? "No Downloaded Files" : "No \(selectedCategory!.rawValue)",
                        subtitle: "Completed downloads appear here and in Apple's Files app under On My iPhone → IDM iOS.",
                        systemImage: selectedCategory?.systemImage ?? "folder"
                    )
                    Spacer()
                } else {
                    List {
                        ForEach(files, id: \.self) { url in
                            let category = FileCategory.classify(filename: url.lastPathComponent)
                            let isZip = url.pathExtension.lowercased() == "zip"
                            HStack(spacing: 12) {
                                Image(systemName: category.systemImage)
                                    .font(.title2)
                                    .foregroundStyle(.cyan)
                                    .frame(width: 32)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(url.lastPathComponent)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(2)

                                    Text("\(fileSizeString(url)) • \(category.rawValue)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Menu {
                                    Button {
                                        previewURL = url
                                    } label: {
                                        Label("Quick Preview", systemImage: "eye")
                                    }

                                    if isZip {
                                        Button {
                                            extractURL = url
                                        } label: {
                                            Label("Extract ZIP / ZIP64 Archive", systemImage: "archivebox.fill")
                                        }
                                    }

                                    if category == .videos {
                                        Button {
                                            shareURL = url
                                        } label: {
                                            Label("Open in External Player (VLC / Infuse)", systemImage: "play.rectangle")
                                        }
                                    }

                                    Button {
                                        checksumURL = url
                                    } label: {
                                        Label("Verify Checksum (SHA-256 / MD5)", systemImage: "checkmark.shield")
                                    }

                                    Button {
                                        shareURL = url
                                    } label: {
                                        Label("Share / Export", systemImage: "square.and.arrow.up")
                                    }
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.title3)
                                        .foregroundStyle(.cyan)
                                }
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
            .onChange(of: selectedCategory) { _ in
                reloadFiles()
            }
            .quickLookPreview($previewURL)
            .sheet(item: Binding(
                get: { shareURL.map { ShareItem(url: $0) } },
                set: { shareURL = $0?.url }
            )) { item in
                ShareSheet(activityItems: [item.url])
            }
            .sheet(item: Binding(
                get: { checksumURL.map { ShareItem(url: $0) } },
                set: { checksumURL = $0?.url }
            )) { item in
                ChecksumSheet(fileURL: item.url)
            }
            .sheet(item: Binding(
                get: { extractURL.map { ShareItem(url: $0) } },
                set: { extractURL = $0?.url }
            )) { item in
                ArchiveExtractSheet(archiveURL: item.url) {
                    reloadFiles()
                }
            }
        }
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryPill(title: "All", isSelected: selectedCategory == nil) {
                    selectedCategory = nil
                }
                ForEach(FileCategory.allCases) { category in
                    categoryPill(title: category.rawValue, isSelected: selectedCategory == category) {
                        selectedCategory = category
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func categoryPill(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.bold())
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isSelected ? Color.cyan : Color.secondary.opacity(0.18))
                .foregroundStyle(isSelected ? .black : .primary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func reloadFiles() {
        files = manager.localFiles(category: selectedCategory)
    }

    private func fileSizeString(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Formatters.bytes(Int64(size))
    }
}

struct ArchiveExtractSheet: View {
    @Environment(\.dismiss) private var dismiss
    let archiveURL: URL
    var onComplete: () -> Void

    @State private var summary: ArchiveSummary?
    @State private var deleteAfterExtract = false
    @State private var isExtracting = false
    @State private var progress: Double = 0
    @State private var currentEntry: String = ""
    @State private var extractedFolder: URL?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Archive") {
                    Text(archiveURL.lastPathComponent)
                        .font(.subheadline.weight(.semibold))
                    if let summary {
                        HStack {
                            Text("Files")
                            Spacer()
                            Text("\(summary.entryCount)\(summary.isZip64 ? " (ZIP64)" : "")")
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("Uncompressed Size")
                            Spacer()
                            Text(Formatters.bytes(summary.totalUncompressedBytes))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Delete archive after verified extraction", isOn: $deleteAfterExtract)
                        .disabled(isExtracting)
                }

                Section("Extraction") {
                    if isExtracting {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: progress)
                                .tint(.cyan)
                            Text("Extracting \(Int(progress * 100))% — \(currentEntry)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else if let extractedFolder {
                        Label("Extracted to \(extractedFolder.lastPathComponent)", systemImage: "checkmark.seal.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(.green)
                    } else if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    } else {
                        Button {
                            startExtraction()
                        } label: {
                            Label("Extract Now (~1 MB RAM Streaming)", systemImage: "archivebox.fill")
                        }
                    }
                }
            }
            .navigationTitle("ZIP / ZIP64 Extractor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                summary = try? ArchiveExtractor.inspect(archiveURL: archiveURL)
            }
        }
    }

    private func startExtraction() {
        isExtracting = true
        errorMessage = nil
        progress = 0
        currentEntry = ""
        let destParent = archiveURL.deletingLastPathComponent()
        let shouldDelete = deleteAfterExtract

        Task {
            do {
                let folder = try await ArchiveExtractor.extract(
                    archiveURL: archiveURL,
                    to: destParent,
                    deleteArchiveAfterSuccess: shouldDelete
                ) { p, entry in
                    await MainActor.run {
                        self.progress = p
                        self.currentEntry = entry
                    }
                }
                await MainActor.run {
                    self.extractedFolder = folder
                    self.isExtracting = false
                    self.onComplete()
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isExtracting = false
                }
            }
        }
    }
}

struct ChecksumSheet: View {
    @Environment(\.dismiss) private var dismiss
    let fileURL: URL

    @State private var algorithm: ChecksumAlgorithm = .sha256
    @State private var expectedHash: String = ""
    @State private var computedHash: String = ""
    @State private var progress: Double = 0
    @State private var isComputing = false
    @State private var copied = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("File") {
                    Text(fileURL.lastPathComponent)
                        .font(.subheadline.weight(.semibold))
                    Picker("Algorithm", selection: $algorithm) {
                        ForEach(ChecksumAlgorithm.allCases) { algo in
                            Text(algo.rawValue).tag(algo)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: algorithm) { _ in
                        computedHash = ""
                        progress = 0
                    }
                }

                Section("Expected Checksum (Optional)") {
                    TextField("Paste expected SHA-256 or MD5 hash", text: $expectedHash)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("Result") {
                    if isComputing {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: progress)
                                .tint(.cyan)
                            Text("Streaming hash... \(Int(progress * 100))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if !computedHash.isEmpty {
                        Text(computedHash)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)

                        if !expectedHash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let ok = ChecksumVerifier.matches(computed: computedHash, expected: expectedHash)
                            Label(
                                ok ? "Checksum Verified (Exact Match)" : "Checksum Mismatch",
                                systemImage: ok ? "checkmark.seal.fill" : "xmark.octagon.fill"
                            )
                            .font(.subheadline.bold())
                            .foregroundStyle(ok ? .green : .red)
                        }

                        Button {
                            UIPasteboard.general.string = computedHash
                            copied = true
                        } label: {
                            Label(copied ? "Copied!" : "Copy Digest", systemImage: "doc.on.doc")
                        }
                    } else if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    } else {
                        Button {
                            compute()
                        } label: {
                            Label("Compute \(algorithm.rawValue)", systemImage: "checkmark.shield")
                        }
                    }
                }
            }
            .navigationTitle("Checksum Verifier")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func compute() {
        isComputing = true
        copied = false
        errorMessage = nil
        progress = 0
        let algo = algorithm
        Task {
            do {
                let digest = try await ChecksumVerifier.computeHash(for: fileURL, algorithm: algo) { p in
                    await MainActor.run {
                        self.progress = p
                    }
                }
                await MainActor.run {
                    self.computedHash = digest
                    self.isComputing = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isComputing = false
                }
            }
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
