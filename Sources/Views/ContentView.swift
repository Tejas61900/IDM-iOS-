import SwiftUI

struct ContentView: View {
    @StateObject private var tabManager = BrowserTabManager()
    @ObservedObject private var downloadManager = DownloadManager.shared
    @ObservedObject private var torrentManager = TorrentManager.shared
    @State private var selectedTab: Int = 0

    private var activeCount: Int {
        downloadManager.items.filter { $0.status == .downloading || $0.status == .probing || $0.status == .queued }.count
    }

    private var activeTorrentCount: Int {
        torrentManager.items.filter { $0.status == .downloading || $0.status == .findingPeers || $0.status == .fetchingMetadata }.count
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            DownloadsView()
                .tabItem {
                    Label("Downloads", systemImage: "arrow.down.circle.fill")
                }
                .badge(activeCount > 0 ? activeCount : 0)
                .tag(0)

            TorrentsView()
                .tabItem {
                    Label("Torrents", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                }
                .badge(activeTorrentCount > 0 ? activeTorrentCount : 0)
                .tag(1)

            WebBrowserView(tabManager: tabManager) {
                selectedTab = 0
            }
            .tabItem {
                Label("Browser", systemImage: "safari.fill")
            }
            .tag(2)

            FilesLibraryView()
                .tabItem {
                    Label("Files", systemImage: "folder.fill")
                }
                .tag(3)

            SettingsView {
                tabManager.refreshAllTabSettings()
            }
            .tabItem {
                Label("Settings", systemImage: "gearshape.fill")
            }
            .tag(4)
        }
        .tint(.cyan)
    }
}
