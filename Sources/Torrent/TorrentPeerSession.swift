import Foundation
import Network
import CryptoKit

/// BitTorrent Peer Wire Protocol (BEP 3) + Extension Protocol (BEP 10) + Metadata Exchange (BEP 9 ut_metadata)
/// over Network.framework TCP sockets.
final class TorrentPeerSession {
    static let blockSize = 16_384 // 16 KB standard BitTorrent block

    private let endpoint: PeerEndpoint
    private let infoHash: Data
    private let peerID: Data
    private let connection: NWConnection
    private let queue: DispatchQueue

    private var peerChoking = true
    private var peerHasPieces = Set<Int>()
    private var peerUtMetadataID: UInt8?
    private var peerMetadataSize: Int?

    init(endpoint: PeerEndpoint, infoHash: Data, peerID: Data) {
        self.endpoint = endpoint
        self.infoHash = infoHash
        self.peerID = peerID
        let nwPort = NWEndpoint.Port(rawValue: endpoint.port) ?? .any
        self.connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: .tcp)
        self.queue = DispatchQueue(label: "com.idmios.peer.\(endpoint.host).\(endpoint.port)")
    }

    func close() {
        connection.cancel()
    }

    /// Performs the 68-byte BitTorrent handshake (advertising BEP 10 extension support).
    func connectAndHandshake(timeoutSeconds: Double = 8) async throws -> Bool {
        try await waitReady(timeoutSeconds: timeoutSeconds)

        var handshake = Data(capacity: 68)
        handshake.append(19)
        handshake.append(contentsOf: "BitTorrent protocol".utf8)
        // 8 reserved bytes: set byte 5 bit 0x10 for BEP 10 extension protocol
        handshake.append(contentsOf: [0, 0, 0, 0, 0, 0x10, 0, 0])
        handshake.append(infoHash)
        handshake.append(peerID)

        try await send(handshake)
        let response = try await readExact(68, timeoutSeconds: timeoutSeconds)
        guard response.count == 68, response[0] == 19 else {
            throw URLError(.badServerResponse)
        }
        let remoteInfoHash = response.subdata(in: 28..<48)
        guard remoteInfoHash == infoHash else {
            throw URLError(.badServerResponse)
        }
        let supportsExtensions = (response[25] & 0x10) != 0
        if supportsExtensions {
            try await sendExtendedHandshake()
        }
        return supportsExtensions
    }

    /// Fetches the raw bencoded `info` dictionary from a peer supporting BEP 9 (`ut_metadata`).
    func fetchMetadata(timeoutSeconds: Double = 15) async throws -> Data {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var pieces: [Int: Data] = [:]
        var expectedSize: Int?
        var requested = false

        while Date() < deadline {
            try Task.checkCancellation()
            let remaining = max(1, deadline.timeIntervalSinceNow)
            let msg = try await readMessage(timeoutSeconds: min(5, remaining))
            guard let msg else { continue } // keep-alive

            if msg.id == 20, msg.payload.count >= 1 {
                let extID = msg.payload[0]
                let body = msg.payload.subdata(in: 1..<msg.payload.count)

                if extID == 0 {
                    parseExtendedHandshake(body)
                    if let utID = peerUtMetadataID, let size = peerMetadataSize, size > 0, !requested {
                        expectedSize = size
                        requested = true
                        let totalPieces = (size + 16_383) / 16_384
                        for p in 0..<totalPieces {
                            let reqDict = Bencode.encode(.dictionary([
                                "msg_type": .integer(0),
                                "piece": .integer(Int64(p))
                            ]))
                            try await sendExtended(id: utID, payload: reqDict)
                        }
                    }
                } else if extID == 1 { // our local ut_metadata id = 1
                    if let decoded = try? Bencode.decode(body),
                       let dict = decoded.value.dictValue,
                       dict["msg_type"]?.intValue == 1,
                       let pieceIdx = dict["piece"]?.intValue {
                        let chunkData = body.subdata(in: decoded.nextOffset..<body.count)
                        pieces[Int(pieceIdx)] = chunkData
                        if let totalSize = expectedSize ?? dict["total_size"]?.intValue.map({ Int($0) }) {
                            expectedSize = totalSize
                            let totalPieces = (totalSize + 16_383) / 16_384
                            if pieces.count == totalPieces {
                                var assembled = Data(capacity: totalSize)
                                for i in 0..<totalPieces {
                                    if let c = pieces[i] { assembled.append(c) }
                                }
                                let digest = Data(Insecure.SHA1.hash(data: assembled))
                                if digest == infoHash {
                                    return assembled
                                } else {
                                    throw TorrentMetadataError.invalidInfoHash
                                }
                            }
                        }
                    }
                }
            }
        }
        throw URLError(.timedOut)
    }

    /// Runs a piece-downloading loop against this peer, coordinating with `TorrentPieceCoordinator`.
    func runDownloadLoop(
        metadata: TorrentMetadata,
        coordinator: TorrentPieceCoordinator,
        onPieceVerified: @escaping @Sendable (Int, Data) async throws -> Void,
        onBytesReceived: @escaping @Sendable (Int) async -> Void
    ) async throws {
        try await sendInterested()

        // Read initial messages briefly to populate bitfield & unchoke state
        let initDeadline = Date().addingTimeInterval(3.5)
        while Date() < initDeadline && peerChoking {
            try Task.checkCancellation()
            if let msg = try? await readMessage(timeoutSeconds: 1.5) {
                handleControlMessage(msg, totalPieces: metadata.pieceCount)
            } else {
                break
            }
        }

        while !Task.isCancelled {
            if peerChoking {
                guard let msg = try await readMessage(timeoutSeconds: 12) else { continue }
                handleControlMessage(msg, totalPieces: metadata.pieceCount)
                continue
            }

            guard let pieceIndex = await coordinator.claimNextPiece(availableFromPeer: peerHasPieces) else {
                if await coordinator.isAllDone() { return }
                // Wait briefly for a `have` message or another piece to become available
                if let msg = try? await readMessage(timeoutSeconds: 4) {
                    handleControlMessage(msg, totalPieces: metadata.pieceCount)
                } else {
                    return
                }
                continue
            }

            let pieceLen = metadata.pieceSize(at: pieceIndex)
            let expectedHash = metadata.pieceHashes[pieceIndex]

            do {
                let pieceData = try await downloadPiece(
                    index: pieceIndex,
                    length: pieceLen,
                    totalPieces: metadata.pieceCount,
                    onBytesReceived: onBytesReceived
                )
                let actualHash = Data(Insecure.SHA1.hash(data: pieceData))
                if actualHash == expectedHash {
                    try await onPieceVerified(pieceIndex, pieceData)
                    await coordinator.markCompleted(piece: pieceIndex)
                } else {
                    await coordinator.releaseClaim(piece: pieceIndex)
                }
            } catch {
                await coordinator.releaseClaim(piece: pieceIndex)
                throw error
            }
        }
    }

    private func downloadPiece(
        index: Int,
        length: Int,
        totalPieces: Int,
        onBytesReceived: @escaping @Sendable (Int) async -> Void
    ) async throws -> Data {
        var buffer = Data(count: length)
        var receivedOffsets = Set<Int>()
        var blockOffsets: [(offset: Int, len: Int)] = []

        var off = 0
        while off < length {
            let len = min(Self.blockSize, length - off)
            blockOffsets.append((off, len))
            off += len
        }

        let pipelineDepth = 8
        var nextToRequest = 0

        func pumpRequests() async throws {
            while nextToRequest < blockOffsets.count && (nextToRequest - receivedOffsets.count) < pipelineDepth {
                let blk = blockOffsets[nextToRequest]
                try await sendRequest(pieceIndex: index, begin: blk.offset, length: blk.len)
                nextToRequest += 1
            }
        }

        try await pumpRequests()

        while receivedOffsets.count < blockOffsets.count {
            try Task.checkCancellation()
            guard let msg = try await readMessage(timeoutSeconds: 15) else { continue }

            if msg.id == 7, msg.payload.count >= 8 {
                let msgPiece = Int(readBE32(msg.payload, at: 0))
                let msgBegin = Int(readBE32(msg.payload, at: 4))
                let block = msg.payload.subdata(in: 8..<msg.payload.count)
                if msgPiece == index && msgBegin + block.count <= length {
                    buffer.replaceSubrange(msgBegin..<(msgBegin + block.count), with: block)
                    if receivedOffsets.insert(msgBegin).inserted {
                        await onBytesReceived(block.count)
                    }
                    try await pumpRequests()
                }
            } else {
                handleControlMessage(msg, totalPieces: totalPieces)
                if peerChoking {
                    throw URLError(.networkConnectionLost)
                }
            }
        }

        return buffer
    }

    private func handleControlMessage(_ msg: WireMessage, totalPieces: Int) {
        switch msg.id {
        case 0: // choke
            peerChoking = true
        case 1: // unchoke
            peerChoking = false
        case 4: // have
            if msg.payload.count >= 4 {
                let idx = Int(readBE32(msg.payload, at: 0))
                if idx >= 0 && idx < totalPieces {
                    peerHasPieces.insert(idx)
                }
            }
        case 5: // bitfield
            for (byteIdx, byte) in msg.payload.enumerated() {
                for bit in 0..<8 {
                    if (byte & (0x80 >> bit)) != 0 {
                        let pieceIdx = byteIdx * 8 + bit
                        if pieceIdx < totalPieces {
                            peerHasPieces.insert(pieceIdx)
                        }
                    }
                }
            }
        case 20: // extended
            if msg.payload.count >= 1, msg.payload[0] == 0 {
                parseExtendedHandshake(msg.payload.subdata(in: 1..<msg.payload.count))
            }
        default:
            break
        }
    }

    private func parseExtendedHandshake(_ payload: Data) {
        guard let decoded = try? Bencode.decode(payload),
              let dict = decoded.value.dictValue else { return }
        if let m = dict["m"]?.dictValue, let ut = m["ut_metadata"]?.intValue {
            peerUtMetadataID = UInt8(clamping: ut)
        }
        if let size = dict["metadata_size"]?.intValue {
            peerMetadataSize = Int(size)
        }
    }

    private func sendExtendedHandshake() async throws {
        let dict = Bencode.encode(.dictionary([
            "m": .dictionary(["ut_metadata": .integer(1)]),
            "v": .bytes(Data("IDM iOS 2.0".utf8))
        ]))
        try await sendExtended(id: 0, payload: dict)
    }

    private func sendExtended(id: UInt8, payload: Data) async throws {
        var body = Data(capacity: 1 + payload.count)
        body.append(id)
        body.append(payload)
        try await sendMessage(id: 20, payload: body)
    }

    private func sendInterested() async throws {
        try await sendMessage(id: 2, payload: Data())
    }

    private func sendRequest(pieceIndex: Int, begin: Int, length: Int) async throws {
        var payload = Data(capacity: 12)
        appendBE(UInt32(pieceIndex), to: &payload)
        appendBE(UInt32(begin), to: &payload)
        appendBE(UInt32(length), to: &payload)
        try await sendMessage(id: 6, payload: payload)
    }

    private func sendMessage(id: UInt8, payload: Data) async throws {
        var frame = Data(capacity: 5 + payload.count)
        appendBE(UInt32(1 + payload.count), to: &frame)
        frame.append(id)
        frame.append(payload)
        try await send(frame)
    }

    private struct WireMessage {
        let id: UInt8
        let payload: Data
    }

    private func readMessage(timeoutSeconds: Double) async throws -> WireMessage? {
        let lenBytes = try await readExact(4, timeoutSeconds: timeoutSeconds)
        let length = Int(readBE32(lenBytes, at: 0))
        if length == 0 { return nil } // keep-alive
        guard length > 0 && length <= 2_097_152 else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        let body = try await readExact(length, timeoutSeconds: timeoutSeconds)
        return WireMessage(id: body[0], payload: body.subdata(in: 1..<body.count))
    }

    private func waitReady(timeoutSeconds: Double) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var done = false
            func finish(_ r: Result<Void, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                cont.resume(with: r)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let e): finish(.failure(e))
                case .cancelled: finish(.failure(CancellationError()))
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(URLError(.timedOut)))
            }
        }
    }

    private func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
    }

    private func readExact(_ count: Int, timeoutSeconds: Double) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let lock = NSLock()
            var done = false
            func finish(_ r: Result<Data, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                cont.resume(with: r)
            }
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, err in
                if let err {
                    finish(.failure(err))
                } else if let data, data.count == count {
                    finish(.success(data))
                } else if isComplete {
                    finish(.failure(URLError(.networkConnectionLost)))
                } else {
                    finish(.failure(URLError(.cannotDecodeRawData)))
                }
            }
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(URLError(.timedOut)))
            }
        }
    }

    private func appendBE(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        data.append(Data(bytes: &be, count: 4))
    }

    private func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        let s = data.startIndex + offset
        return (UInt32(data[s]) << 24)
            | (UInt32(data[s + 1]) << 16)
            | (UInt32(data[s + 2]) << 8)
            | UInt32(data[s + 3])
    }
}

/// Thread-safe piece picker supporting Sequential mode and Selective File downloading.
actor TorrentPieceCoordinator {
    private var requiredPieces: Set<Int>
    private var completedPieces: Set<Int>
    private var inFlightPieces: Set<Int> = []
    private var sequential: Bool

    init(requiredPieces: Set<Int>, completedPieces: Set<Int> = [], sequential: Bool = false) {
        self.requiredPieces = requiredPieces
        self.completedPieces = completedPieces
        self.sequential = sequential
    }

    func updateSelection(requiredPieces: Set<Int>, sequential: Bool) {
        self.requiredPieces = requiredPieces
        self.sequential = sequential
    }

    func claimNextPiece(availableFromPeer peerPieces: Set<Int>) -> Int? {
        let candidates = requiredPieces
            .subtracting(completedPieces)
            .subtracting(inFlightPieces)
            .intersection(peerPieces)

        guard !candidates.isEmpty else { return nil }
        let picked: Int?
        if sequential {
            picked = candidates.min()
        } else {
            picked = candidates.first
        }
        if let p = picked {
            inFlightPieces.insert(p)
        }
        return picked
    }

    func markCompleted(piece: Int) {
        inFlightPieces.remove(piece)
        completedPieces.insert(piece)
    }

    func releaseClaim(piece: Int) {
        inFlightPieces.remove(piece)
    }

    func isAllDone() -> Bool {
        requiredPieces.subtracting(completedPieces).isEmpty
    }

    func progressSnapshot() -> (completed: Int, total: Int) {
        let done = requiredPieces.intersection(completedPieces).count
        return (done, requiredPieces.count)
    }
}
