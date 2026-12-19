import Foundation
import Darwin

enum TorrentStatus: String, Codable, Equatable {
    case fetchingMetadata
    case findingPeers
    case downloading
    case paused
    case completed
    case failed
}

struct TorrentTaskItem: Identifiable, Codable, Equatable {
    let id: UUID
    var infoHashHex: String
    var name: String
    var magnetURI: String?
    var metadata: TorrentMetadata?
    var status: TorrentStatus
    var sequentialDownload: Bool
    var selectedFileIDs: Set<Int>
    var completedPieces: Set<Int>
    var downloadedBytes: Int64
    var speedBytesPerSec: Double
    var connectedPeers: Int
    var seeders: Int
    var leechers: Int
    var errorMessage: String?
    var createdAt: Date

    var totalSelectedBytes: Int64 {
        guard let metadata else { return 0 }
        return metadata.files
            .filter { selectedFileIDs.contains($0.id) }
            .reduce(Int64(0)) { $0 + $1.length }
    }

    var totalRequiredPieces: Int {
        guard let metadata else { return 0 }
        return metadata.requiredPieceIndices(selectedFileIDs: selectedFileIDs).count
    }

    var completedRequiredPieces: Int {
        guard let metadata else { return 0 }
        let req = metadata.requiredPieceIndices(selectedFileIDs: selectedFileIDs)
        return req.intersection(completedPieces).count
    }

    var progress: Double {
        if status == .completed { return 1.0 }
        let total = totalRequiredPieces
        guard total > 0 else { return 0.0 }
        return min(1.0, Double(completedRequiredPieces) / Double(total))
    }
}

/// Native iOS BitTorrent engine manager (POSIX streaming disk I/O, RLIMIT_NOFILE raise, <= 60 peers/torrent).
@MainActor
final class TorrentManager: ObservableObject {
    static let shared = TorrentManager()
    static let maxPeersPerTorrent = 60

    @Published private(set) var items: [TorrentTaskItem] = []

    private let trackerClient = TrackerClient()
    private let fileManager = FileManager.default
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private let localPeerID: Data

    var torrentsDirectory: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Downloads/Torrents", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var metadataURL: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? fileManager.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("torrents.json")
    }

    private init() {
        Self.raiseFileDescriptorLimit()
        var pid = Data("-ID2000-".utf8)
        for _ in 0..<12 {
            pid.append(UInt8.random(in: 48...57))
        }
        self.localPeerID = pid
        loadItems()
    }

    /// Raises iOS RLIMIT_NOFILE above the default 256 so multi-peer sockets + POSIX disk handles never hit EMFILE.
    private static func raiseFileDescriptorLimit() {
        var limit = rlimit()
        if getrlimit(RLIMIT_NOFILE, &limit) == 0 {
            let desired: rlim_t = min(limit.rlim_max, 4096)
            if limit.rlim_cur < desired {
                limit.rlim_cur = desired
                _ = setrlimit(RLIMIT_NOFILE, &limit)
            }
        }
    }

    @discardableResult
    func addMagnet(_ uriString: String, sequential: Bool = false) throws -> TorrentTaskItem {
        let magnet = try MagnetLink.parse(uriString)
        if let existing = items.first(where: { $0.infoHashHex == magnet.infoHashHex }) {
            return existing
        }

        let item = TorrentTaskItem(
            id: UUID(),
            infoHashHex: magnet.infoHashHex,
            name: magnet.displayName ?? "Magnet \(magnet.infoHashHex.prefix(8))",
            magnetURI: uriString,
            metadata: nil,
            status: .fetchingMetadata,
            sequentialDownload: sequential,
            selectedFileIDs: [],
            completedPieces: [],
            downloadedBytes: 0,
            speedBytesPerSec: 0,
            connectedPeers: 0,
            seeders: 0,
            leechers: 0,
            errorMessage: nil,
            createdAt: Date()
        )
        items.insert(item, at: 0)
        saveItems()
        startTorrent(item.id)
        return item
    }

    @discardableResult
    func addTorrentFile(url: URL, sequential: Bool = false) throws -> TorrentTaskItem {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        return try addTorrentData(data, sequential: sequential)
    }

    @discardableResult
    func addTorrentData(_ data: Data, sequential: Bool = false) throws -> TorrentTaskItem {
        let meta = try TorrentMetadata.parse(torrentData: data)
        if let existing = items.first(where: { $0.infoHashHex == meta.infoHashHex }) {
            return existing
        }

        let allFileIDs = Set(meta.files.map(\.id))
        let item = TorrentTaskItem(
            id: UUID(),
            infoHashHex: meta.infoHashHex,
            name: meta.name,
            magnetURI: nil,
            metadata: meta,
            status: .findingPeers,
            sequentialDownload: sequential,
            selectedFileIDs: allFileIDs,
            completedPieces: [],
            downloadedBytes: 0,
            speedBytesPerSec: 0,
            connectedPeers: 0,
            seeders: 0,
            leechers: 0,
            errorMessage: nil,
            createdAt: Date()
        )
        items.insert(item, at: 0)
        saveItems()
        startTorrent(item.id)
        return item
    }

    func pause(_ id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks[id] = nil
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].status = .paused
            items[idx].speedBytesPerSec = 0
            items[idx].connectedPeers = 0
            saveItems()
        }
    }

    func resume(_ id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[idx].status != .completed else { return }
        items[idx].errorMessage = nil
        items[idx].status = items[idx].metadata == nil ? .fetchingMetadata : .findingPeers
        saveItems()
        startTorrent(id)
    }

    func toggleFileSelection(torrentID: UUID, fileID: Int) {
        guard let idx = items.firstIndex(where: { $0.id == torrentID }) else { return }
        if items[idx].selectedFileIDs.contains(fileID) {
            if items[idx].selectedFileIDs.count > 1 {
                items[idx].selectedFileIDs.remove(fileID)
            }
        } else {
            items[idx].selectedFileIDs.insert(fileID)
        }
        saveItems()
    }

    func setSequential(torrentID: UUID, enabled: Bool) {
        guard let idx = items.firstIndex(where: { $0.id == torrentID }) else { return }
        items[idx].sequentialDownload = enabled
        saveItems()
    }

    func delete(_ id: UUID, deleteFiles: Bool = false) {
        activeTasks[id]?.cancel()
        activeTasks[id] = nil
        if let idx = items.firstIndex(where: { $0.id == id }) {
            let item = items[idx]
            if deleteFiles, let meta = item.metadata {
                let target = torrentsDirectory.appendingPathComponent(meta.name)
                try? fileManager.removeItem(at: target)
            }
            items.remove(at: idx)
            saveItems()
        }
    }

    private func startTorrent(_ id: UUID) {
        guard activeTasks[id] == nil else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runTorrent(id: id)
        }
        activeTasks[id] = task
    }

    private func runTorrent(id: UUID) async {
        defer { activeTasks[id] = nil }
        guard let startIdx = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[startIdx]

        let infoHash: Data
        let trackers: [URL]
        if let meta = item.metadata {
            infoHash = meta.infoHash
            trackers = meta.trackers
        } else if let uri = item.magnetURI, let magnet = try? MagnetLink.parse(uri) {
            infoHash = magnet.infoHash
            trackers = magnet.trackers
        } else {
            updateItem(id) {
                $0.status = .failed
                $0.errorMessage = "Missing torrent metadata or magnet link."
            }
            return
        }

        // Step 1: Discover peers from HTTP/HTTPS + UDP trackers
        let announceResult = await trackerClient.announceAll(
            trackers: trackers,
            infoHash: infoHash,
            peerID: localPeerID,
            left: item.totalSelectedBytes
        )

        if Task.isCancelled { return }

        updateItem(id) {
            $0.seeders = announceResult.seeders
            $0.leechers = announceResult.leechers
        }

        let peers = Array(announceResult.peers.prefix(Self.maxPeersPerTorrent))
        guard !peers.isEmpty else {
            updateItem(id) {
                $0.status = .failed
                $0.errorMessage = "No peers returned by trackers yet. Tap Resume to retry."
            }
            return
        }

        // Step 2: If started from a magnet link, fetch `info` metadata via BEP 9 ut_metadata
        var metadata = item.metadata
        if metadata == nil {
            updateItem(id) { $0.status = .fetchingMetadata }
            for peer in peers.prefix(12) {
                if Task.isCancelled { return }
                let session = TorrentPeerSession(endpoint: peer, infoHash: infoHash, peerID: localPeerID)
                defer { session.close() }
                if let supportsExt = try? await session.connectAndHandshake(timeoutSeconds: 6),
                   supportsExt,
                   let rawInfo = try? await session.fetchMetadata(timeoutSeconds: 12),
                   let parsed = try? TorrentMetadata.parseInfoBytes(rawInfo, expectedInfoHash: infoHash, trackers: trackers) {
                    metadata = parsed
                    let allIDs = Set(parsed.files.map(\.id))
                    updateItem(id) {
                        $0.metadata = parsed
                        $0.name = parsed.name
                        $0.selectedFileIDs = allIDs
                        $0.status = .downloading
                    }
                    break
                }
            }
        }

        guard let resolvedMeta = metadata else {
            updateItem(id) {
                $0.status = .failed
                $0.errorMessage = "Could not fetch magnet metadata from peers. Tap Resume to retry."
            }
            return
        }

        if let freshIdx = items.firstIndex(where: { $0.id == id }) {
            item = items[freshIdx]
        }

        let requiredPieces = resolvedMeta.requiredPieceIndices(selectedFileIDs: item.selectedFileIDs)
        if requiredPieces.subtracting(item.completedPieces).isEmpty {
            updateItem(id) {
                $0.status = .completed
                $0.speedBytesPerSec = 0
                $0.connectedPeers = 0
            }
            return
        }

        updateItem(id) { $0.status = .downloading }

        let coordinator = TorrentPieceCoordinator(
            requiredPieces: requiredPieces,
            completedPieces: item.completedPieces,
            sequential: item.sequentialDownload
        )
        let speedCounter = SpeedCounter()
        let baseDir = torrentsDirectory

        let monitorTask = Task { [weak self] in
            var lastBytes: Int64 = 0
            var lastTime = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 750_000_000)
                let now = Date()
                let (bytes, activePeers) = await speedCounter.snapshot()
                let dt = now.timeIntervalSince(lastTime)
                let speed = dt > 0 ? Double(max(0, bytes - lastBytes)) / dt : 0
                lastBytes = bytes
                lastTime = now
                await MainActor.run {
                    self?.updateItem(id, save: false) {
                        $0.speedBytesPerSec = speed
                        $0.connectedPeers = activePeers
                    }
                }
            }
        }
        defer { monitorTask.cancel() }

        let maxConcurrentPeers = min(12, peers.count)
        await withTaskGroup(of: Void.self) { group in
            var iter = peers.makeIterator()

            func launchNext() {
                guard let peer = iter.next() else { return }
                group.addTask { [weak self] in
                    guard let self else { return }
                    let session = TorrentPeerSession(endpoint: peer, infoHash: infoHash, peerID: self.localPeerID)
                    defer { session.close() }
                    do {
                        _ = try await session.connectAndHandshake(timeoutSeconds: 7)
                        await speedCounter.peerConnected()
                        defer { Task { await speedCounter.peerDisconnected() } }

                        try await session.runDownloadLoop(
                            metadata: resolvedMeta,
                            coordinator: coordinator,
                            onPieceVerified: { pieceIdx, pieceData in
                                try Self.writePiecePOSIX(
                                    pieceIndex: pieceIdx,
                                    data: pieceData,
                                    metadata: resolvedMeta,
                                    rootDirectory: baseDir
                                )
                                await MainActor.run {
                                    self.updateItem(id, save: true) {
                                        $0.completedPieces.insert(pieceIdx)
                                        $0.downloadedBytes += Int64(pieceData.count)
                                    }
                                }
                            },
                            onBytesReceived: { count in
                                await speedCounter.addBytes(Int64(count))
                            }
                        )
                    } catch {
                        // Peer dropped or timed out; move on to next peer
                    }
                }
            }

            for _ in 0..<maxConcurrentPeers {
                launchNext()
            }

            while await group.next() != nil {
                let allDone = await coordinator.isAllDone()
                if Task.isCancelled || allDone {
                    group.cancelAll()
                    break
                }
                launchNext()
            }
        }

        if Task.isCancelled { return }

        if await coordinator.isAllDone() {
            updateItem(id) {
                $0.status = .completed
                $0.speedBytesPerSec = 0
                $0.connectedPeers = 0
            }
        } else {
            updateItem(id) {
                $0.status = .paused
                $0.speedBytesPerSec = 0
                $0.connectedPeers = 0
                $0.errorMessage = "Peers disconnected before completion. Tap Resume to re-announce."
            }
        }
    }

    /// Writes a verified piece using POSIX-style FileHandle seeking (no mmap Jetsam kills on 5 GB+ torrents).
    nonisolated private static func writePiecePOSIX(
        pieceIndex: Int,
        data: Data,
        metadata: TorrentMetadata,
        rootDirectory: URL
    ) throws {
        let fm = FileManager.default
        let spans = metadata.fileSpans(forPiece: pieceIndex)
        for span in spans {
            let fileURL = rootDirectory.appendingPathComponent(span.relativePath)
            let parent = fileURL.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: fileURL.path) {
                fm.createFile(atPath: fileURL.path, contents: nil)
            }
            let handle = try FileHandle(forUpdating: fileURL)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(span.fileOffset))
            let slice = data.subdata(in: span.pieceOffset..<(span.pieceOffset + span.length))
            try handle.write(contentsOf: slice)
        }
    }

    private func updateItem(_ id: UUID, save: Bool = true, _ mutate: (inout TorrentTaskItem) -> Void) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[idx])
        if save { saveItems() }
    }

    private func loadItems() {
        guard let data = try? Data(contentsOf: metadataURL),
              let decoded = try? JSONDecoder().decode([TorrentTaskItem].self, from: data) else {
            return
        }
        items = decoded.map { item in
            var copy = item
            if copy.status == .downloading || copy.status == .findingPeers || copy.status == .fetchingMetadata {
                copy.status = .paused
                copy.speedBytesPerSec = 0
                copy.connectedPeers = 0
            }
            return copy
        }
    }

    private func saveItems() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: metadataURL, options: .atomic)
        }
    }
}

private actor SpeedCounter {
    private var bytes: Int64 = 0
    private var activePeers: Int = 0

    func addBytes(_ delta: Int64) { bytes += delta }
    func peerConnected() { activePeers += 1 }
    func peerDisconnected() { activePeers = max(0, activePeers - 1) }

    func snapshot() -> (Int64, Int) {
        (bytes, activePeers)
    }
}
