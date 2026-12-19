import SwiftUI

@main
struct IDMiOSApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        BackgroundScheduler.shared.register()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
                .onOpenURL { incomingURL in
                    handleIncomingURL(incomingURL)
                }
                .onChange(of: scenePhase) { newPhase in
                    if newPhase == .background {
                        BackgroundScheduler.shared.syncScheduleWithSettings()
                    }
                }
        }
    }

    @MainActor
    private func handleIncomingURL(_ incomingURL: URL) {
        let scheme = incomingURL.scheme?.lowercased() ?? ""

        if scheme == "magnet" {
            _ = try? TorrentManager.shared.addMagnet(incomingURL.absoluteString)
            return
        }

        if incomingURL.isFileURL && incomingURL.pathExtension.lowercased() == "torrent" {
            _ = try? TorrentManager.shared.addTorrentFile(url: incomingURL)
            return
        }

        guard scheme == "idmios" else { return }
        guard let components = URLComponents(url: incomingURL, resolvingAgainstBaseURL: false),
              let rawTarget = components.queryItems?.first(where: { $0.name == "url" })?.value else {
            return
        }

        if rawTarget.lowercased().hasPrefix("magnet:?") {
            _ = try? TorrentManager.shared.addMagnet(rawTarget)
            return
        }

        guard let targetURL = URL(string: rawTarget),
              let targetScheme = targetURL.scheme?.lowercased(),
              targetScheme == "http" || targetScheme == "https" else {
            return
        }
        let filename = components.queryItems?.first(where: { $0.name == "filename" })?.value
        let referer = components.queryItems?.first(where: { $0.name == "referer" })?.value
        DownloadManager.shared.enqueue(
            url: targetURL,
            filename: filename,
            hasCustomFilename: !(filename?.isEmpty ?? true),
            referer: referer
        )
    }
}
