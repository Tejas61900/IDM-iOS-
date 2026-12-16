import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings = AppSettings.shared
    var onBrowserSettingsChanged: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Download Engine") {
                    Stepper("Default Threads: \(settings.defaultThreadCount)", value: $settings.defaultThreadCount, in: 1...16)
                    Stepper("Max Concurrent Downloads: \(settings.maxConcurrentDownloads)", value: $settings.maxConcurrentDownloads, in: 1...5)
                    Stepper("Auto-Retry Attempts: \(settings.autoRetryCount)", value: $settings.autoRetryCount, in: 0...10)
                    Toggle("Keep Screen Awake During Downloads", isOn: $settings.keepScreenAwake)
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
                        Text("IDM iOS v1.0.0")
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
