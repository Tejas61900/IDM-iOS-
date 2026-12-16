import SwiftUI

struct ContentView: View {
    @StateObject private var browserVM = BrowserViewModel()
    @ObservedObject private var downloadManager = DownloadManager.shared
    @State private var selectedTab: Int = 0

    private var activeCount: Int {
        downloadManager.items.filter { $0.status == .downloading || $0.status == .probing || $0.status == .queued }.count
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            DownloadsView()
                .tabItem {
                    Label("Downloads", systemImage: "arrow.down.circle.fill")
                }
                .badge(activeCount > 0 ? activeCount : 0)
                .tag(0)

            WebBrowserView(viewModel: browserVM) {
                selectedTab = 0
            }
            .tabItem {
                Label("Browser", systemImage: "safari.fill")
            }
            .tag(1)

            FilesLibraryView()
                .tabItem {
                    Label("Files", systemImage: "folder.fill")
                }
                .tag(2)

            SettingsView {
                browserVM.refreshAdBlockerState()
                browserVM.applyUserAgent()
            }
            .tabItem {
                Label("Settings", systemImage: "gearshape.fill")
            }
            .tag(3)
        }
        .tint(.cyan)
    }
}
