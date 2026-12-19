import Foundation
import Network
import UIKit

@MainActor
final class NetworkPowerMonitor: ObservableObject {
    static let shared = NetworkPowerMonitor()

    @Published private(set) var isOnWiFi: Bool = true
    @Published private(set) var isConnected: Bool = true
    @Published private(set) var batteryPercent: Int = 100
    @Published private(set) var isCharging: Bool = false

    var onPolicyViolation: ((String) -> Void)?

    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.idmios.networkmonitor")

    private init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateBatteryState()

        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateBatteryState()
                self?.evaluatePolicy()
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateBatteryState()
                self?.evaluatePolicy()
            }
        }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor in
                guard let self else { return }
                self.isConnected = connected
                self.isOnWiFi = wifi
                self.evaluatePolicy()
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    func blockingReason(wifiOnly: Bool, minBatteryPercent: Int) -> String? {
        if wifiOnly && !isOnWiFi {
            return "Waiting for Wi-Fi (Wi-Fi Only enabled)"
        }
        if minBatteryPercent > 0 && !isCharging && batteryPercent > 0 && batteryPercent < minBatteryPercent {
            return "Paused: battery below \(minBatteryPercent)% (\(batteryPercent)%)"
        }
        return nil
    }

    private func updateBatteryState() {
        let level = UIDevice.current.batteryLevel
        if level >= 0 {
            batteryPercent = Int((level * 100).rounded())
        } else {
            batteryPercent = 100
        }
        let state = UIDevice.current.batteryState
        isCharging = (state == .charging || state == .full)
    }

    private func evaluatePolicy() {
        let settings = AppSettings.shared
        if let reason = blockingReason(
            wifiOnly: settings.wifiOnlyDownloads,
            minBatteryPercent: settings.pauseBelowBatteryPercent
        ) {
            onPolicyViolation?(reason)
        }
    }
}
