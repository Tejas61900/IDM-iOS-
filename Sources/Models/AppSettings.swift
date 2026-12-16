import Foundation
import SwiftUI

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @AppStorage("defaultThreadCountV2") var defaultThreadCount: Int = 32
    @AppStorage("maxConcurrentDownloads") var maxConcurrentDownloads: Int = 3
    @AppStorage("keepScreenAwake") var keepScreenAwake: Bool = true
    @AppStorage("backgroundKeepAlive") var backgroundKeepAlive: Bool = true
    @AppStorage("clipboardAutoDetect") var clipboardAutoDetect: Bool = true
    @AppStorage("adBlockerEnabled") var adBlockerEnabled: Bool = true
    @AppStorage("desktopModeEnabled") var desktopModeEnabled: Bool = false
    @AppStorage("autoRetryCount") var autoRetryCount: Int = 4
    @AppStorage("homepageURL") var homepageURL: String = "https://www.google.com"

    private init() {}
}
