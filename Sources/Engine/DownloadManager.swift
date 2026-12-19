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

    func fetchHLSVariants(url: URL, referer: String?, userAgent: String?, cookieHeader: String?) async -> [HLSVariant] {
        (try? await hlsDownloader.fetchVariants(from: url, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)) ?? []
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

    func clearCompleted() {
        items.removeAll { $0.status == .completed }
        saveItems()
    }

    func localFiles() -> [URL] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: downloadsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls.sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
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
        let maxConcurrent = max(1, AppSettings.shared.maxConcurrentDownloads)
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

        do {
            let outputURL: URL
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
