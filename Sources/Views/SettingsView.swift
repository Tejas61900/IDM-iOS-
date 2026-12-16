import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings = AppSettings.shared
    var onBrowserSettingsChanged: () -> Void

    private let threadPresets = [8, 16, 24, 32]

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

                    Stepper("Max Concurrent Downloads: \(settings.maxConcurrentDownloads)", value: $settings.maxConcurrentDownloads, in: 1...5)
                    Stepper("Auto-Retry Attempts: \(settings.autoRetryCount)", value: $settings.autoRetryCount, in: 0...10)
                    Toggle("Background Keep-Alive", isOn: $settings.backgroundKeepAlive)
                    Toggle("Keep Screen Awake", isOn: $settings.keepScreenAwake)
                    Toggle("Clipboard Link Auto-Detect", isOn: $settings.clipboardAutoDetect)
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
                        Text("IDM iOS v1.2.0")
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
