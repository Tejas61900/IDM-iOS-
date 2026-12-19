import Foundation
import UIKit
import SwiftUI

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var items: [DownloadItem] = []

    private let multiDownloader = MultiThreadDownloader()
    private let hlsDownloader = HLSDownloader()
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var lastProgressSaveAt: [UUID: Date] = [:]

    private let fileManager = FileManager.default

    var downloadsDirectory: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var tempRootDirectory: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = appSupport.appendingPathComponent("IDMChunks", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    private var legacyCachesTempRootDirectory: URL {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("IDMChunks", isDirectory: true)
    }

    private var metadataURL: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? fileManager.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("downloads.json")
    }

    private init() {
        loadItems()
        updateRuntimeAssertions()
        NetworkPowerMonitor.shared.onPolicyViolation = { [weak self] reason in
            self?.pauseActiveForPolicy(reason: reason)
        }
    }

    func enqueue(
        url: URL,
        filename: String? = nil,
        hasCustomFilename: Bool = false,
        threadCount: Int? = nil,
        referer: String? = nil,
        userAgent: String? = nil,
        cookieHeader: String? = nil
    ) {
        let isHLS = url.pathExtension.lowercased() == "m3u8" || url.absoluteString.lowercased().contains(".m3u8")
        let provided = filename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isExplicitCustom = hasCustomFilename && !(provided ?? "").isEmpty
        let cleanName = sanitizeFilename((provided?.isEmpty == false ? provided! : inferFilename(from: url, isHLS: isHLS)))
        let threads = threadCount ?? AppSettings.shared.defaultThreadCount

        let item = DownloadItem(
            url: url,
            filename: cleanName,
            hasCustomFilename: isExplicitCustom,
            kind: isHLS ? .hls : .http,
            status: .queued,
            threadCount: min(max(1, threads), 32),
            referer: referer,
            userAgent: userAgent,
            cookieHeader: cookieHeader
        )

        items.insert(item, at: 0)
        saveItems()
        processQueue()
    }

    func enqueueBatch(urls: [URL], threadCount: Int? = nil, referer: String? = nil) {
        let existingActive = Set(items.filter { $0.status != .completed }.map { $0.url.absoluteString })
        for url in urls.reversed() {
            guard !existingActive.contains(url.absoluteString) else { continue }
            enqueue(url: url, threadCount: threadCount, referer: referer)
        }
    }

    func fetchHLSVariants(url: URL, referer: String?, userAgent: String?, cookieHeader: String?) async -> [HLSVariant] {
        (try? await hlsDownloader.fetchVariants(from: url, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)) ?? []
    }

    /// Replaces an expired signed URL while preserving all already-downloaded chunks on disk.
    func refreshURL(for id: UUID, newURL: URL, referer: String? = nil, cookieHeader: String? = nil) async -> Result<Void, Error> {
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            return .failure(NSError(domain: "DownloadManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Download item not found"]))
        }

        let item = items[idx]
        let effectiveReferer = (referer?.isEmpty == false) ? referer : item.referer
        let effectiveCookie = (cookieHeader?.isEmpty == false) ? cookieHeader : item.cookieHeader

        do {
            let probe = try await multiDownloader.probeWithRangeGet(
                url: newURL,
                referer: effectiveReferer,
                userAgent: item.userAgent,
                cookieHeader: effectiveCookie
            )
            if item.totalBytes > 0 && probe.totalBytes > 0 && probe.totalBytes != item.totalBytes {
                return .failure(DownloadEngineError.remoteFileChanged(expected: item.totalBytes, actual: probe.totalBytes))
            }
            if let currentIdx = items.firstIndex(where: { $0.id == id }) {
                items[currentIdx].url = newURL
                items[currentIdx].resolvedURL = probe.finalURL
                items[currentIdx].referer = effectiveReferer
                items[currentIdx].cookieHeader = effectiveCookie
                items[currentIdx].errorMessage = nil
                items[currentIdx].status = .queued
                saveItems()
                processQueue()
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    func pause(_ id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks[id] = nil
        lastProgressSaveAt[id] = nil
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].status = .paused
            items[idx].speedBytesPerSec = 0
            saveItems()
        }
        updateRuntimeAssertions()
        processQueue()
    }

    func resume(_ id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[idx].status != .completed else { return }
        items[idx].status = .queued
        items[idx].errorMessage = nil
        saveItems()
        processQueue()
    }

    func retry(_ id: UUID) {
        resume(id)
    }

    func delete(_ id: UUID, deleteLocalFile: Bool = true) {
        activeTasks[id]?.cancel()
        activeTasks[id] = nil
        lastProgressSaveAt[id] = nil

        if let idx = items.firstIndex(where: { $0.id == id }) {
            let item = items[idx]
            if deleteLocalFile, let path = item.localFilePath {
                try? fileManager.removeItem(atPath: path)
            }
            let tempDir = tempRootDirectory.appendingPathComponent(item.id.uuidString, isDirectory: true)
            try? fileManager.removeItem(at: tempDir)
            let legacyDir = legacyCachesTempRootDirectory.appendingPathComponent(item.id.uuidString, isDirectory: true)
            try? fileManager.removeItem(at: legacyDir)
            items.remove(at: idx)
            saveItems()
        }
        updateRuntimeAssertions()
        processQueue()
    }

    func pauseAll() {
        for item in items where item.status == .downloading || item.status == .probing || item.status == .merging || item.status == .queued {
            activeTasks[item.id]?.cancel()
            activeTasks[item.id] = nil
            lastProgressSaveAt[item.id] = nil
            if let idx = items.firstIndex(where: { $0.id == item.id }) {
                items[idx].status = .paused
                items[idx].speedBytesPerSec = 0
            }
        }
        saveItems()
        updateRuntimeAssertions()
    }

    private func pauseActiveForPolicy(reason: String) {
        var changed = false
        for item in items where item.status == .downloading || item.status == .probing || item.status == .queued {
            activeTasks[item.id]?.cancel()
            activeTasks[item.id] = nil
            lastProgressSaveAt[item.id] = nil
            if let idx = items.firstIndex(where: { $0.id == item.id }) {
                items[idx].status = .paused
                items[idx].speedBytesPerSec = 0
                items[idx].errorMessage = reason
                changed = true
            }
        }
        if changed {
            saveItems()
            updateRuntimeAssertions()
        }
    }

    var hasActiveOrQueuedDownloads: Bool {
        items.contains {
            $0.status == .queued || $0.status == .probing || $0.status == .downloading || $0.status == .merging
        }
    }

    func resumePausedForScheduledRun() {
        var changed = false
        for idx in items.indices where items[idx].status == .paused {
            items[idx].status = .queued
            items[idx].errorMessage = nil
            changed = true
        }
        if changed {
            saveItems()
        }
        processQueue()
    }

    func clearCompleted() {
        items.removeAll { $0.status == .completed }
        saveItems()
    }

    /// Scans both the root Downloads directory and Smart Category subfolders.
    func localFiles(category: FileCategory? = nil) -> [URL] {
        var collected: [URL] = []
        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey, .isDirectoryKey]

        if let enumerator = fileManager.enumerator(
            at: downloadsDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if !isDir {
                    if let category {
                        if FileCategory.classify(filename: fileURL.lastPathComponent) == category {
                            collected.append(fileURL)
                        }
                    } else {
                        collected.append(fileURL)
                    }
                }
            }
        }

        return collected.sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
    }

    private func destinationDirectory(for filename: String) -> URL {
        guard AppSettings.shared.smartCategoryFolders else {
            return downloadsDirectory
        }
        let category = FileCategory.classify(filename: filename)
        let dir = downloadsDirectory.appendingPathComponent(category.rawValue, isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func tempDirectory(for id: UUID) -> URL {
        let primary = tempRootDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        let legacy = legacyCachesTempRootDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        if !fileManager.fileExists(atPath: primary.path) && fileManager.fileExists(atPath: legacy.path) {
            try? fileManager.moveItem(at: legacy, to: primary)
        }
        return primary
    }

    private func processQueue() {
        let settings = AppSettings.shared
        if let blockReason = NetworkPowerMonitor.shared.blockingReason(
            wifiOnly: settings.wifiOnlyDownloads,
            minBatteryPercent: settings.pauseBelowBatteryPercent
        ) {
            pauseActiveForPolicy(reason: blockReason)
            return
        }

        let maxConcurrent = max(1, settings.maxConcurrentDownloads)
        let runningCount = activeTasks.count
        guard runningCount < maxConcurrent else {
            updateRuntimeAssertions()
            return
        }

        let slots = maxConcurrent - runningCount
        let candidates = items.filter { $0.status == .queued }.prefix(slots)

        for item in candidates {
            startDownload(item)
        }
        updateRuntimeAssertions()
    }

    private func startDownload(_ item: DownloadItem) {
        guard activeTasks[item.id] == nil else { return }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runDownload(id: item.id)
        }
        activeTasks[item.id] = task
        updateRuntimeAssertions()
    }

    private func runDownload(id: UUID) async {
        guard let startIdx = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[startIdx].status != .completed else {
            activeTasks[id] = nil
            updateRuntimeAssertions()
            processQueue()
            return
        }

        let tempDir = tempDirectory(for: id)
        if items[startIdx].kind == .http && !items[startIdx].chunks.isEmpty {
            items[startIdx].status = multiDownloader.hasPendingMerge(in: tempDir) ? .merging : .downloading
        } else {
            items[startIdx].status = .probing
        }
        items[startIdx].errorMessage = nil
        saveItems()

        let currentItem = items[startIdx]
        let destDir = downloadsDirectory
        let maxRetries = AppSettings.shared.autoRetryCount
        let enableDynamicStealing = AppSettings.shared.dynamicChunkStealing
        let speedLimit = AppSettings.shared.speedLimitBytesPerSec

        do {
            var outputURL: URL
            if currentItem.kind == .hls {
                if let idx = items.firstIndex(where: { $0.id == id }) {
                    items[idx].status = .downloading
                }
                outputURL = try await hlsDownloader.download(
                    item: currentItem,
                    tempDirectory: tempDir,
                    destinationDirectory: destDir,
                    onProgress: { [weak self] done, total, bytes, speed in
                        await MainActor.run {
                            guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                            self.items[idx].hlsCompletedSegments = done
                            self.items[idx].hlsTotalSegments = total
                            self.items[idx].downloadedBytes = bytes
                            self.items[idx].speedBytesPerSec = speed
                            self.saveItemsThrottled(for: id)
                        }
                    },
                    onMerging: { [weak self] mergeFraction in
                        await MainActor.run {
                            guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                            self.items[idx].status = .merging
                            self.items[idx].speedBytesPerSec = 0
                            self.items[idx].mergeProgress = mergeFraction
                        }
                    }
                )
            } else {
                outputURL = try await multiDownloader.download(
                    item: currentItem,
                    tempDirectory: tempDir,
                    destinationDirectory: destDir,
                    maxRetries: maxRetries,
                    enableDynamicStealing: enableDynamicStealing,
                    speedLimitBytesPerSec: speedLimit,
                    onChunksInitialized: { [weak self] chunks, totalBytes, supportsRange, discoveredFilename, finalURL in
                        await MainActor.run {
                            guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                            self.items[idx].chunks = chunks
                            self.items[idx].totalBytes = totalBytes
                            self.items[idx].supportsRange = supportsRange
                            self.items[idx].resolvedURL = finalURL
                            if let discovered = discoveredFilename, !discovered.isEmpty, !self.items[idx].hasCustomFilename {
                                self.items[idx].filename = discovered
                            }
                            self.items[idx].status = .downloading
                            self.saveItems()
                        }
                    },
                    onDownloadStarted: { [weak self] chunks, downloaded in
                        await MainActor.run {
                            guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                            self.items[idx].chunks = chunks
                            self.items[idx].downloadedBytes = downloaded
                            self.items[idx].status = .downloading
                            self.saveItems()
                        }
                    },
                    onProgress: { [weak self] chunks, downloaded, speed in
                        await MainActor.run {
                            guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                            self.items[idx].chunks = chunks
                            self.items[idx].downloadedBytes = downloaded
                            self.items[idx].speedBytesPerSec = speed
                            self.saveItemsThrottled(for: id)
                        }
                    },
                    onMerging: { [weak self] mergeFraction in
                        await MainActor.run {
                            guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                            let statusChanged = self.items[idx].status != .merging
                            self.items[idx].status = .merging
                            self.items[idx].speedBytesPerSec = 0
                            self.items[idx].mergeProgress = mergeFraction
                            if statusChanged {
                                self.saveItems()
                            }
                        }
                    }
                )
            }

            // Atomic same-volume move into Smart Category Folder (zero extra disk copy)
            let categoryDir = destinationDirectory(for: outputURL.lastPathComponent)
            if categoryDir.standardizedFileURL != outputURL.deletingLastPathComponent().standardizedFileURL {
                var target = categoryDir.appendingPathComponent(outputURL.lastPathComponent)
                if fileManager.fileExists(atPath: target.path) {
                    let ext = target.pathExtension
                    let stem = target.deletingPathExtension().lastPathComponent
                    var counter = 1
                    while fileManager.fileExists(atPath: target.path) {
                        let nextName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
                        target = categoryDir.appendingPathComponent(nextName)
                        counter += 1
                    }
                }
                if (try? fileManager.moveItem(at: outputURL, to: target)) != nil {
                    outputURL = target
                }
            }

            if let idx = items.firstIndex(where: { $0.id == id }) {
                let finalSize = (try? fileManager.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? items[idx].downloadedBytes
                items[idx].status = .completed
                items[idx].downloadedBytes = finalSize
                items[idx].totalBytes = max(items[idx].totalBytes, finalSize)
                items[idx].speedBytesPerSec = 0
                items[idx].mergeProgress = 1.0
                items[idx].localFilePath = outputURL.path
                items[idx].filename = outputURL.lastPathComponent
                saveItems()
            }
        } catch is CancellationError {
            // Pause already updated status
        } catch let engineError as DownloadEngineError {
            if let idx = items.firstIndex(where: { $0.id == id }), items[idx].status != .paused {
                items[idx].status = .awaitingRefresh
                items[idx].speedBytesPerSec = 0
                items[idx].errorMessage = engineError.localizedDescription
                saveItems()
            }
        } catch {
            if let idx = items.firstIndex(where: { $0.id == id }), items[idx].status != .paused {
                items[idx].status = .failed
                items[idx].speedBytesPerSec = 0
                items[idx].errorMessage = error.localizedDescription
                saveItems()
            }
        }

        activeTasks[id] = nil
        lastProgressSaveAt[id] = nil
        updateRuntimeAssertions()
        processQueue()
    }

    private func saveItemsThrottled(for id: UUID) {
        let now = Date()
        if let last = lastProgressSaveAt[id], now.timeIntervalSince(last) < 3.0 {
            return
        }
        lastProgressSaveAt[id] = now
        saveItems()
    }

    private func updateRuntimeAssertions() {
        let hasActive = !activeTasks.isEmpty
        UIApplication.shared.isIdleTimerDisabled = AppSettings.shared.keepScreenAwake && hasActive
        BackgroundKeepAlive.shared.setActive(AppSettings.shared.backgroundKeepAlive && hasActive)
    }

    private func inferFilename(from url: URL, isHLS: Bool) -> String {
        let raw = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        if !raw.isEmpty && raw != "/" {
            return raw
        }
        return isHLS ? "stream_\(Int(Date().timeIntervalSince1970)).ts" : "download_\(Int(Date().timeIntervalSince1970)).bin"
    }

    private func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: ":/\\?%*|\"<>")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "download_\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    private func saveItems() {
        do {
            let data = try JSONEncoder().encode(items)
            try data.write(to: metadataURL, options: .atomic)
        } catch {
            // Ignore persistence errors
        }
    }

    private func loadItems() {
        guard let data = try? Data(contentsOf: metadataURL),
              var decoded = try? JSONDecoder().decode([DownloadItem].self, from: data) else {
            return
        }
        for idx in decoded.indices {
            if decoded[idx].status == .downloading || decoded[idx].status == .probing || decoded[idx].status == .merging || decoded[idx].status == .queued {
                decoded[idx].status = .paused
                decoded[idx].speedBytesPerSec = 0
            }
            if decoded[idx].status != .completed && decoded[idx].kind == .http && !decoded[idx].chunks.isEmpty {
                let dir = tempDirectory(for: decoded[idx].id)
                let onDisk = multiDownloader.downloadedBytesOnDisk(for: decoded[idx].chunks, in: dir)
                if onDisk > 0 {
                    decoded[idx].downloadedBytes = onDisk
                }
            }
        }
        items = decoded
    }
}
