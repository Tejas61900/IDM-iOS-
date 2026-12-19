import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings = AppSettings.shared
    var onBrowserSettingsChanged: () -> Void

    private let threadPresets = [8, 16, 24, 32]
    private let speedLimits: [(label: String, mbps: Double)] = [
        ("Unlimited", 0),
        ("2 MB/s", 2),
        ("5 MB/s", 5),
        ("10 MB/s", 10),
        ("25 MB/s", 25)
    ]
    private let batteryThresholds: [(label: String, percent: Int)] = [
        ("Off", 0),
        ("15%", 15),
        ("20%", 20),
        ("30%", 30)
    ]

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.0"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Download Engine (5G Optimized)") {
                    Stepper("Default Threads: \(settings.defaultThreadCount)", value: $settings.defaultThreadCount, in: 1...32)

                    HStack(spacing: 8) {
                        ForEach(threadPresets, id: \.self) { count in
                            Button("\(count)T") {
                                settings.defaultThreadCount = count
                            }
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(settings.defaultThreadCount == count ? Color.cyan : Color.secondary.opacity(0.2))
                            .foregroundStyle(settings.defaultThreadCount == count ? .black : .primary)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .buttonStyle(.plain)
                        }
                    }

                    Toggle("Dynamic Chunk Stealing", isOn: $settings.dynamicChunkStealing)

                    Picker("Speed Limit", selection: $settings.speedLimitMBps) {
                        ForEach(speedLimits, id: \.mbps) { option in
                            Text(option.label).tag(option.mbps)
                        }
                    }

                    Stepper("Max Concurrent Downloads: \(settings.maxConcurrentDownloads)", value: $settings.maxConcurrentDownloads, in: 1...5)
                    Stepper("Auto-Retry Attempts: \(settings.autoRetryCount)", value: $settings.autoRetryCount, in: 0...10)
                    Toggle("Wi-Fi Only Downloads", isOn: $settings.wifiOnlyDownloads)

                    Picker("Pause Below Battery", selection: $settings.pauseBelowBatteryPercent) {
                        ForEach(batteryThresholds, id: \.percent) { option in
                            Text(option.label).tag(option.percent)
                        }
                    }

                    Toggle("Background Keep-Alive", isOn: $settings.backgroundKeepAlive)
                    Toggle("Keep Screen Awake", isOn: $settings.keepScreenAwake)
                    Toggle("Clipboard Link Auto-Detect", isOn: $settings.clipboardAutoDetect)
                }

                Section("Storage & Organization") {
                    Toggle("Smart Category Folders", isOn: $settings.smartCategoryFolders)
                }

                Section("Built-in Browser") {
                    Toggle("Ad & Popup Blocker", isOn: $settings.adBlockerEnabled)
                        .onChange(of: settings.adBlockerEnabled) { _ in
                            onBrowserSettingsChanged()
                        }
                    Toggle("Desktop Mode", isOn: $settings.desktopModeEnabled)
                        .onChange(of: settings.desktopModeEnabled) { _ in
                            onBrowserSettingsChanged()
                        }
                    TextField("Homepage URL", text: $settings.homepageURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                Section("About") {
                    HStack {
                        Text("App")
                        Spacer()
                        Text("IDM iOS v\(appVersion)")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("URL Scheme")
                        Spacer()
                        Text("idmios://add?url=...")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Storage Location")
                        Spacer()
                        Text("On My iPhone → IDM iOS")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
        }
    }
}
