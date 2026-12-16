import SwiftUI

struct AddDownloadSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var settings = AppSettings.shared

    @State private var urlString: String = ""
    @State private var customFilename: String = ""
    @State private var threadCount: Int = AppSettings.shared.defaultThreadCount
    @State private var referer: String = ""
    @State private var showError: Bool = false

    private let presets = [8, 16, 24, 32]

    var body: some View {
        NavigationStack {
            Form {
                Section("Download URL") {
                    TextField("https://example.com/file.zip or .m3u8", text: $urlString)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    Button {
                        if let paste = UIPasteboard.general.string {
                            urlString = paste.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                    }
                }

                Section("Options") {
                    TextField("Filename (auto-detected if blank)", text: $customFilename)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Stepper("Threads: \(threadCount)", value: $threadCount, in: 1...32)

                    HStack(spacing: 8) {
                        ForEach(presets, id: \.self) { count in
                            Button("\(count)T") {
                                threadCount = count
                            }
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(threadCount == count ? Color.cyan : Color.secondary.opacity(0.2))
                            .foregroundStyle(threadCount == count ? .black : .primary)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .buttonStyle(.plain)
                        }
                    }

                    TextField("Referer URL (optional)", text: $referer)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                if showError {
                    Section {
                        Text("Please enter a valid http:// or https:// URL.")
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("New Download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") {
                        startDownload()
                    }
                    .bold()
                }
            }
        }
    }

    private func startDownload() {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            showError = true
            return
        }

        let name = customFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = referer.trimmingCharacters(in: .whitespacesAndNewlines)

        DownloadManager.shared.enqueue(
            url: url,
            filename: name.isEmpty ? nil : name,
            hasCustomFilename: !name.isEmpty,
            threadCount: threadCount,
            referer: ref.isEmpty ? nil : ref
        )
        dismiss()
    }
}
