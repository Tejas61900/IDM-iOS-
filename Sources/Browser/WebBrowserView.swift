import SwiftUI
import WebKit

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct WebBrowserView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @ObservedObject var downloadManager = DownloadManager.shared
    @ObservedObject var settings = AppSettings.shared
    @FocusState private var addressFocused: Bool

    var onDownloadStarted: () -> Void

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: 0) {
                    addressBar
                    if viewModel.isLoading {
                        ProgressView(value: viewModel.estimatedProgress)
                            .progressViewStyle(.linear)
                            .tint(.cyan)
                    }
                    WebViewContainer(webView: viewModel.webView)
                    bottomToolbar
                }

                if !viewModel.detectedMedia.isEmpty {
                    Button {
                        viewModel.showMediaSheet = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.title2)
                            Text("\(viewModel.detectedMedia.count)")
                                .font(.headline.bold())
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.cyan)
                        .foregroundStyle(.black)
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                    }
                    .padding(.trailing, 16)
                    .padding(.bottom, 64)
                }
            }
            .navigationBarHidden(true)
            .sheet(isPresented: $viewModel.showMediaSheet) {
                detectedMediaSheet
            }
            .alert(item: $viewModel.pendingPrompt) { prompt in
                Alert(
                    title: Text("Download File?"),
                    message: Text("\(prompt.suggestedFilename)\n\nThreads: \(settings.defaultThreadCount)"),
                    primaryButton: .default(Text("Download")) {
                        downloadManager.enqueue(
                            url: prompt.url,
                            filename: prompt.suggestedFilename,
                            hasCustomFilename: false,
                            threadCount: settings.defaultThreadCount,
                            referer: prompt.referer
                        )
                        onDownloadStarted()
                    },
                    secondaryButton: .cancel()
                )
            }
        }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: settings.adBlockerEnabled ? "shield.lefthalf.filled" : "globe")
                    .foregroundStyle(settings.adBlockerEnabled ? .cyan : .secondary)
                    .font(.subheadline)

                TextField("Search or enter URL", text: $viewModel.urlText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit {
                        viewModel.navigate(to: viewModel.urlText)
                    }

                if !viewModel.urlText.isEmpty && addressFocused {
                    Button {
                        viewModel.urlText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            Button {
                viewModel.reloadOrStop()
            } label: {
                Image(systemName: viewModel.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.body.weight(.medium))
                    .frame(width: 32, height: 32)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var bottomToolbar: some View {
        HStack {
            Button { viewModel.goBack() } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!viewModel.canGoBack)

            Spacer()

            Button { viewModel.goForward() } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!viewModel.canGoForward)

            Spacer()

            Button {
                if let url = URL(string: settings.homepageURL) {
                    viewModel.webView.load(URLRequest(url: url))
                }
            } label: {
                Image(systemName: "house")
            }

            Spacer()

            Button {
                settings.desktopModeEnabled.toggle()
                viewModel.applyUserAgent()
                viewModel.webView.reload()
            } label: {
                Image(systemName: settings.desktopModeEnabled ? "desktopcomputer" : "iphone")
                    .foregroundStyle(settings.desktopModeEnabled ? .cyan : .primary)
            }

            Spacer()

            Button {
                viewModel.showMediaSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.doc")
                    if !viewModel.detectedMedia.isEmpty {
                        Text("\(viewModel.detectedMedia.count)")
                            .font(.caption.bold())
                    }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var detectedMediaSheet: some View {
        NavigationStack {
            List {
                if viewModel.detectedMedia.isEmpty {
                    ContentUnavailableViewCompat(
                        title: "No Media Detected Yet",
                        subtitle: "Play a video or browse a page with downloadable media—1DM sniffer will capture it automatically.",
                        systemImage: "waveform.path.ecg"
                    )
                } else {
                    ForEach(viewModel.detectedMedia) { media in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(media.isHLS ? "HLS STREAM (.m3u8)" : "MEDIA / FILE")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(media.isHLS ? Color.purple.opacity(0.2) : Color.cyan.opacity(0.2))
                                    .foregroundStyle(media.isHLS ? .purple : .cyan)
                                    .clipShape(Capsule())

                                Spacer()

                                Button {
                                    downloadManager.enqueue(
                                        url: media.url,
                                        filename: media.title,
                                        hasCustomFilename: media.isHLS,
                                        threadCount: settings.defaultThreadCount,
                                        referer: media.pageURL?.absoluteString
                                    )
                                    viewModel.showMediaSheet = false
                                    onDownloadStarted()
                                } label: {
                                    Label("Download", systemImage: "arrow.down.circle.fill")
                                        .font(.subheadline.bold())
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.cyan)
                                .foregroundStyle(.black)
                            }

                            Text(media.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)

                            Text(media.url.absoluteString)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("Captured Media")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { viewModel.showMediaSheet = false }
                }
            }
        }
    }
}

struct ContentUnavailableViewCompat: View {
    let title: String
    let subtitle: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}
