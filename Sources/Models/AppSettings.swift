import Foundation
import SwiftUI

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @AppStorage("defaultThreadCountV2") var defaultThreadCount: Int = 32
    @AppStorage("maxConcurrentDownloads") var maxConcurrentDownloads: Int = 3
    @AppStorage("dynamicChunkStealing") var dynamicChunkStealing: Bool = true
    @AppStorage("speedLimitMBps") var speedLimitMBps: Double = 0
    @AppStorage("wifiOnlyDownloads") var wifiOnlyDownloads: Bool = false
    @AppStorage("pauseBelowBatteryPercent") var pauseBelowBatteryPercent: Int = 0
    @AppStorage("smartCategoryFolders") var smartCategoryFolders: Bool = true
    @AppStorage("keepScreenAwake") var keepScreenAwake: Bool = true
    @AppStorage("backgroundKeepAlive") var backgroundKeepAlive: Bool = true
    @AppStorage("overnightSchedulerEnabled") var overnightSchedulerEnabled: Bool = false
    @AppStorage("overnightStartHour") var overnightStartHour: Int = 2
    @AppStorage("clipboardAutoDetect") var clipboardAutoDetect: Bool = true
    @AppStorage("adBlockerEnabled") var adBlockerEnabled: Bool = true
    @AppStorage("desktopModeEnabled") var desktopModeEnabled: Bool = false
    @AppStorage("autoRetryCount") var autoRetryCount: Int = 4
    @AppStorage("homepageURL") var homepageURL: String = "https://www.google.com"

    var speedLimitBytesPerSec: Int64 {
        guard speedLimitMBps > 0 else { return 0 }
        return Int64(speedLimitMBps * 1_048_576.0)
    }

    private init() {}
}
