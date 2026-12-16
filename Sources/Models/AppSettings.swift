import Foundation
import SwiftUI

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @AppStorage("defaultThreadCount") var defaultThreadCount: Int = 8
    @AppStorage("maxConcurrentDownloads") var maxConcurrentDownloads: Int = 3
    @AppStorage("keepScreenAwake") var keepScreenAwake: Bool = true
    @AppStorage("adBlockerEnabled") var adBlockerEnabled: Bool = true
    @AppStorage("desktopModeEnabled") var desktopModeEnabled: Bool = false
    @AppStorage("autoRetryCount") var autoRetryCount: Int = 3
    @AppStorage("homepageURL") var homepageURL: String = "https://www.google.com"

    private init() {}
}
