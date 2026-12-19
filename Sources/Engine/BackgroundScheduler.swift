import Foundation
import BackgroundTasks

/// Manages overnight `BGProcessingTask` scheduling so iOS can wake IDM iOS while plugged in
/// to finish queued or paused large downloads unattended.
final class BackgroundScheduler {
    static let shared = BackgroundScheduler()
    static let taskIdentifier = "com.idmios.app.nightly-download"

    private var isRegistered = false

    private init() {}

    func register() {
        guard !isRegistered else { return }
        isRegistered = true

        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { [weak self] task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self?.handleProcessingTask(processingTask)
        }
    }

    @MainActor
    func syncScheduleWithSettings() {
        let settings = AppSettings.shared
        scheduleIfNeeded(
            enabled: settings.overnightSchedulerEnabled,
            startHour: settings.overnightStartHour
        )
    }

    func scheduleIfNeeded(enabled: Bool, startHour: Int) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        guard enabled else { return }

        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = true
        request.earliestBeginDate = Self.nextScheduledDate(forHour: startHour)

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Silently ignore simulator or background-refresh-disabled submission errors.
        }
    }

    /// Computes the next occurrence of `hour:00` (local time), rolling to tomorrow if already passed.
    static func nextScheduledDate(
        forHour hour: Int,
        from referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> Date {
        let clampedHour = min(max(0, hour), 23)
        var components = calendar.dateComponents([.year, .month, .day], from: referenceDate)
        components.hour = clampedHour
        components.minute = 0
        components.second = 0

        if let todayTarget = calendar.date(from: components), todayTarget > referenceDate {
            return todayTarget
        }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: referenceDate) ?? referenceDate.addingTimeInterval(86_400)
        var nextComponents = calendar.dateComponents([.year, .month, .day], from: tomorrow)
        nextComponents.hour = clampedHour
        nextComponents.minute = 0
        nextComponents.second = 0
        return calendar.date(from: nextComponents) ?? referenceDate.addingTimeInterval(3_600)
    }

    private func handleProcessingTask(_ task: BGProcessingTask) {
        let runner = Task { @MainActor in
            let manager = DownloadManager.shared
            let settings = AppSettings.shared

            guard settings.overnightSchedulerEnabled else {
                task.setTaskCompleted(success: true)
                return
            }

            manager.resumePausedForScheduledRun()

            // Poll until all active/queued downloads finish or iOS expires the background window.
            while !Task.isCancelled && manager.hasActiveOrQueuedDownloads {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }

            let finishedCleanly = !Task.isCancelled
            self.scheduleIfNeeded(
                enabled: settings.overnightSchedulerEnabled,
                startHour: settings.overnightStartHour
            )
            task.setTaskCompleted(success: finishedCleanly)
        }

        task.expirationHandler = {
            runner.cancel()
            Task { @MainActor in
                DownloadManager.shared.pauseAll()
                BackgroundScheduler.shared.syncScheduleWithSettings()
            }
        }
    }
}
