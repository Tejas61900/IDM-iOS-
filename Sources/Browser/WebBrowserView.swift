import SwiftUI
import WebKit

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct HLSQualitySelection: Identifiable {
    let id = UUID()
    let media: DetectedMedia
    let variants: [HLSVariant]
    let cookieHeader: String?
    let userAgent: String?
}

struct WebBrowserView: View {
    @ObservedObject var tabManager: BrowserTabManager
    @ObservedObject var downloadManager = DownloadManager.shared
    @ObservedObject var settings = AppSettings.shared

    @State private var showTabsSheet = false
    @State private var showBookmarksSheet = false

    var onDownloadStarted: () -> Void

    var body: some View {
        ActiveBrowserTabView(
            viewModel: tabManager.activeTab,
            tabManager: tabManager,
            showTabsSheet: $showTabsSheet,
            showBookmarksSheet: $showBookmarksSheet,
            onDownloadStarted: onDownloadStarted
        )
        .id(tabManager.activeTabID)
        .sheet(isPresented: $showTabsSheet) {
            tabsSheet
        }
        .sheet(isPresented: $showBookmarksSheet) {
            bookmarksSheet
        }
    }

    private var tabsSheet: some View {
        NavigationStack {
            List {
                ForEach(tabManager.tabs) { tab in
                    HStack(spacing: 10) {
                        Image(systemName: tab.isPrivate ? "eye.slash.fill" : "globe")
                            .foregroundStyle(tab.isPrivate ? .purple : .cyan)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(tab.pageTitle)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(tab.urlText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer()

                        if tab.id == tabManager.activeTabID {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.cyan)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        tabManager.selectTab(tab.id)
                        showTabsSheet = false
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            tabManager.closeTab(tab.id)
                        } label: {
                            Label("Close", systemImage: "xmark")
                        }
                    }
                }
            }
            .navigationTitle("Tabs (\(tabManager.tabs.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        tabManager.addTab(isPrivate: true)
                        showTabsSheet = false
                    } label: {
                        Label("Private", systemImage: "eye.slash")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            tabManager.addTab(isPrivate: false)
                            showTabsSheet = false
                        } label: {
                            Image(systemName: "plus")
                        }
                        Button("Done") { showTabsSheet = false }
                    }
                }
            }
        }
    }

    private var bookmarksSheet: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        tabManager.toggleBookmark(
                            title: tabManager.activeTab.pageTitle,
                            urlString: tabManager.activeTab.urlText
                        )
                    } label: {
                        let saved = tabManager.isBookmarked(tabManager.activeTab.urlText)
                        Label(
                            saved ? "Remove Current Page Bookmark" : "Bookmark Current Page",
                            systemImage: saved ? "star.slash.fill" : "star.fill"
                        )
                        .foregroundStyle(saved ? .orange : .cyan)
                    }
                }

                Section("Saved Bookmarks") {
                    if tabManager.bookmarks.isEmpty {
                        Text("No bookmarks yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(tabManager.bookmarks) { item in
                            Button {
                                tabManager.activeTab.navigate(to: item.urlString)
                                showBookmarksSheet = false
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(item.urlString)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    tabManager.removeBookmark(item.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showBookmarksSheet = false }
                }
            }
        }
    }
}

private struct ActiveBrowserTabView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @ObservedObject var tabManager: BrowserTabManager
    @ObservedObject var downloadManager = DownloadManager.shared
    @ObservedObject var settings = AppSettings.shared
    @FocusState private var addressFocused: Bool

    @Binding var showTabsSheet: Bool
    @Binding var showBookmarksSheet: Bool

    @State private var qualitySelection: HLSQualitySelection?
    @State private var isProbingQuality: Bool = false

    var onDownloadStarted: () -> Void

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: 0) {
                    addressBar
                    if viewModel.isLoading {
                        ProgressView(value: viewModel.estimatedProgress)
                            .progressViewStyle(.linear)
                            .tint(viewModel.isPrivate ? .purple : .cyan)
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
            .sheet(item: $qualitySelection) { selection in
                hlsQualitySheet(selection)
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
                            referer: prompt.referer,
                            userAgent: prompt.userAgent,
                            cookieHeader: prompt.cookieHeader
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
                Image(systemName: viewModel.isPrivate ? "eye.slash.fill" : (settings.adBlockerEnabled ? "shield.lefthalf.filled" : "globe"))
                    .foregroundStyle(viewModel.isPrivate ? .purple : (settings.adBlockerEnabled ? .cyan : .secondary))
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
            .background(viewModel.isPrivate ? Color.purple.opacity(0.18) : Color(.secondarySystemBackground))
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
                showBookmarksSheet = true
            } label: {
                Image(systemName: tabManager.isBookmarked(viewModel.urlText) ? "star.fill" : "star")
                    .foregroundStyle(tabManager.isBookmarked(viewModel.urlText) ? .yellow : .primary)
            }

            Spacer()

            Button {
                showTabsSheet = true
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(viewModel.isPrivate ? Color.purple : Color.primary, lineWidth: 1.5)
                        .frame(width: 22, height: 22)
                    Text("\(tabManager.tabs.count)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(viewModel.isPrivate ? .purple : .primary)
                }
            }

            Spacer()

            Button {
                settings.desktopModeEnabled.toggle()
                tabManager.refreshAllTabSettings()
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
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var detectedMediaSheet: some View {
        NavigationStack {
            List {
                if viewModel.detectedMedia.isEmpty {
                    ContentUnavailableViewCompat(
                        title: "No Media Detected Yet",
                        subtitle: "Play a video or browse a page with downloadable media—the sniffer will capture it automatically.",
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
                                    handleMediaDownload(media)
                                } label: {
                                    if isProbingQuality && media.isHLS {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Label(media.isHLS ? "Quality" : "Download", systemImage: "arrow.down.circle.fill")
                                            .font(.subheadline.bold())
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.cyan)
                                .foregroundStyle(.black)
                                .disabled(isProbingQuality)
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

    private func handleMediaDownload(_ media: DetectedMedia) {
        Task {
            let cookies = await viewModel.cookieHeader(for: media.url)
            let ua = viewModel.currentUserAgent()
            if media.isHLS {
                isProbingQuality = true
                let variants = await downloadManager.fetchHLSVariants(
                    url: media.url,
                    referer: media.pageURL?.absoluteString,
                    userAgent: ua,
                    cookieHeader: cookies
                )
                isProbingQuality = false

                if variants.count > 1 {
                    viewModel.showMediaSheet = false
                    qualitySelection = HLSQualitySelection(
                        media: media,
                        variants: variants,
                        cookieHeader: cookies,
                        userAgent: ua
                    )
                    return
                }
            }

            downloadManager.enqueue(
                url: media.url,
                filename: media.title,
                hasCustomFilename: media.isHLS,
                threadCount: settings.defaultThreadCount,
                referer: media.pageURL?.absoluteString,
                userAgent: ua,
                cookieHeader: cookies
            )
            viewModel.showMediaSheet = false
            onDownloadStarted()
        }
    }

    private func hlsQualitySheet(_ selection: HLSQualitySelection) -> some View {
        NavigationStack {
            List {
                Section("Select Video Quality") {
                    ForEach(selection.variants) { variant in
                        Button {
                            let base = (selection.media.title as NSString).deletingPathExtension
                            let resTag = variant.resolution.map { "_\($0)" } ?? ""
                            let name = "\(base)\(resTag).mp4"
                            downloadManager.enqueue(
                                url: variant.url,
                                filename: name,
                                hasCustomFilename: true,
                                threadCount: settings.defaultThreadCount,
                                referer: selection.media.pageURL?.absoluteString,
                                userAgent: selection.userAgent,
                                cookieHeader: selection.cookieHeader
                            )
                            qualitySelection = nil
                            onDownloadStarted()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(variant.resolution ?? "Stream Variant")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(variant.label)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.cyan)
                            }
                        }
                    }
                }
            }
            .navigationTitle("HLS Quality Picker")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { qualitySelection = nil }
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
