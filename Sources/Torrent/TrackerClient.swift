import Foundation
import Network

struct PeerEndpoint: Hashable, Sendable {
    let host: String
    let port: UInt16
}

struct TrackerAnnounceResponse: Sendable {
    let interval: Int
    let seeders: Int
    let leechers: Int
    let peers: [PeerEndpoint]
}

/// Supports HTTP/HTTPS (BEP 3 / BEP 7 / BEP 23) and UDP (BEP 15) BitTorrent trackers.
final class TrackerClient {
    static let defaultPublicTrackers: [URL] = [
        URL(string: "udp://tracker.opentrackr.org:1337/announce")!,
        URL(string: "udp://open.stealth.si:80/announce")!,
        URL(string: "udp://tracker.torrent.eu.org:451/announce")!,
        URL(string: "https://tracker.tamersunion.org:443/announce")!
    ]

    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 15
        self.session = URLSession(configuration: config)
    }

    func announceAll(
        trackers: [URL],
        infoHash: Data,
        peerID: Data,
        port: UInt16 = 6881,
        uploaded: Int64 = 0,
        downloaded: Int64 = 0,
        left: Int64 = 0
    ) async -> (peers: [PeerEndpoint], seeders: Int, leechers: Int) {
        let effective = trackers.isEmpty ? Self.defaultPublicTrackers : trackers
        var allPeers = Set<PeerEndpoint>()
        var maxSeeders = 0
        var maxLeechers = 0

        await withTaskGroup(of: TrackerAnnounceResponse?.self) { group in
            for tracker in effective.prefix(10) {
                group.addTask {
                    try? await self.announce(
                        trackerURL: tracker,
                        infoHash: infoHash,
                        peerID: peerID,
                        port: port,
                        uploaded: uploaded,
                        downloaded: downloaded,
                        left: left
                    )
                }
            }
            for await result in group {
                if let r = result {
                    for p in r.peers { allPeers.insert(p) }
                    maxSeeders = max(maxSeeders, r.seeders)
                    maxLeechers = max(maxLeechers, r.leechers)
                }
            }
        }
        return (Array(allPeers), maxSeeders, maxLeechers)
    }

    func announce(
        trackerURL: URL,
        infoHash: Data,
        peerID: Data,
        port: UInt16,
        uploaded: Int64,
        downloaded: Int64,
        left: Int64
    ) async throws -> TrackerAnnounceResponse {
        let scheme = trackerURL.scheme?.lowercased() ?? ""
        if scheme == "udp" {
            return try await announceUDP(
                trackerURL: trackerURL,
                infoHash: infoHash,
                peerID: peerID,
                port: port,
                uploaded: uploaded,
                downloaded: downloaded,
                left: left
            )
        } else if scheme == "http" || scheme == "https" {
            return try await announceHTTP(
                trackerURL: trackerURL,
                infoHash: infoHash,
                peerID: peerID,
                port: port,
                uploaded: uploaded,
                downloaded: downloaded,
                left: left
            )
        }
        throw URLError(.unsupportedURL)
    }

    private func announceHTTP(
        trackerURL: URL,
        infoHash: Data,
        peerID: Data,
        port: UInt16,
        uploaded: Int64,
        downloaded: Int64,
        left: Int64
    ) async throws -> TrackerAnnounceResponse {
        let separator = trackerURL.absoluteString.contains("?") ? "&" : "?"
        let query = [
            "info_hash=\(percentEncodeBinary(infoHash))",
            "peer_id=\(percentEncodeBinary(peerID))",
            "port=\(port)",
            "uploaded=\(uploaded)",
            "downloaded=\(downloaded)",
            "left=\(max(0, left))",
            "compact=1",
            "numwant=80",
            "event=started"
        ].joined(separator: "&")

        guard let fullURL = URL(string: trackerURL.absoluteString + separator + query) else {
            throw URLError(.badURL)
        }

        var req = URLRequest(url: fullURL)
        req.setValue("IDMiOS/2.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }

        let decoded = try Bencode.decode(data)
        guard let dict = decoded.value.dictValue else {
            throw URLError(.cannotParseResponse)
        }

        let interval = Int(dict["interval"]?.intValue ?? 1800)
        let seeders = Int(dict["complete"]?.intValue ?? 0)
        let leechers = Int(dict["incomplete"]?.intValue ?? 0)

        var peers: [PeerEndpoint] = []
        if let compact4 = dict["peers"]?.dataValue {
            peers.append(contentsOf: Self.parseCompactIPv4Peers(compact4))
        } else if let peerList = dict["peers"]?.listValue {
            for entry in peerList {
                if let ip = entry["ip"]?.stringValue,
                   let p = entry["port"]?.intValue,
                   p > 0 && p <= 65535 {
                    peers.append(PeerEndpoint(host: ip, port: UInt16(p)))
                }
            }
        }
        if let compact6 = dict["peers6"]?.dataValue {
            peers.append(contentsOf: Self.parseCompactIPv6Peers(compact6))
        }

        return TrackerAnnounceResponse(interval: interval, seeders: seeders, leechers: leechers, peers: peers)
    }

    /// BEP 15 UDP Tracker Protocol (connect -> announce) over Network.framework UDP.
    private func announceUDP(
        trackerURL: URL,
        infoHash: Data,
        peerID: Data,
        port: UInt16,
        uploaded: Int64,
        downloaded: Int64,
        left: Int64
    ) async throws -> TrackerAnnounceResponse {
        guard let host = trackerURL.host,
              let portNum = NWEndpoint.Port(rawValue: UInt16(trackerURL.port ?? 80)) else {
            throw URLError(.badURL)
        }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: portNum, using: .udp)
        let queue = DispatchQueue(label: "com.idmios.udp-tracker.\(UUID().uuidString)")
        defer { conn.cancel() }

        try await waitUntilReady(conn, queue: queue, timeoutSeconds: 6)

        // Step 1: Connect request (16 bytes)
        let txID1 = UInt32.random(in: 1...UInt32.max)
        var connectReq = Data(capacity: 16)
        appendBE(UInt64(0x41727101980), to: &connectReq)
        appendBE(UInt32(0), to: &connectReq) // action = connect
        appendBE(txID1, to: &connectReq)

        let connectResp = try await sendAndReceiveUDP(conn, payload: connectReq, timeoutSeconds: 6)
        guard connectResp.count >= 16,
              readBE32(connectResp, at: 0) == 0,
              readBE32(connectResp, at: 4) == txID1 else {
            throw URLError(.badServerResponse)
        }
        let connectionID = readBE64(connectResp, at: 8)

        // Step 2: Announce request (98 bytes)
        let txID2 = UInt32.random(in: 1...UInt32.max)
        var annReq = Data(capacity: 98)
        appendBE(connectionID, to: &annReq)
        appendBE(UInt32(1), to: &annReq) // action = announce
        appendBE(txID2, to: &annReq)
        annReq.append(infoHash)
        annReq.append(peerID)
        appendBE(UInt64(max(0, downloaded)), to: &annReq)
        appendBE(UInt64(max(0, left)), to: &annReq)
        appendBE(UInt64(max(0, uploaded)), to: &annReq)
        appendBE(UInt32(2), to: &annReq) // event = started
        appendBE(UInt32(0), to: &annReq) // IP = default
        appendBE(UInt32.random(in: 1...UInt32.max), to: &annReq) // key
        appendBE(UInt32(bitPattern: Int32(80)), to: &annReq) // num_want
        appendBE(port, to: &annReq)

        let annResp = try await sendAndReceiveUDP(conn, payload: annReq, timeoutSeconds: 6)
        guard annResp.count >= 20,
              readBE32(annResp, at: 0) == 1,
              readBE32(annResp, at: 4) == txID2 else {
            throw URLError(.badServerResponse)
        }

        let interval = Int(readBE32(annResp, at: 8))
        let leechers = Int(readBE32(annResp, at: 12))
        let seeders = Int(readBE32(annResp, at: 16))
        let peerBlob = annResp.subdata(in: 20..<annResp.count)
        let peers = Self.parseCompactIPv4Peers(peerBlob)

        return TrackerAnnounceResponse(interval: interval, seeders: seeders, leechers: leechers, peers: peers)
    }

    private func waitUntilReady(_ conn: NWConnection, queue: DispatchQueue, timeoutSeconds: Double) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var resumed = false
            func finish(_ result: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                cont.resume(with: result)
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let err):
                    finish(.failure(err))
                case .cancelled:
                    finish(.failure(CancellationError()))
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(URLError(.timedOut)))
            }
        }
    }

    private func sendAndReceiveUDP(_ conn: NWConnection, payload: Data, timeoutSeconds: Double) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let lock = NSLock()
            var resumed = false
            func finish(_ result: Result<Data, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                cont.resume(with: result)
            }

            conn.send(content: payload, completion: .contentProcessed { sendErr in
                if let sendErr {
                    finish(.failure(sendErr))
                    return
                }
                conn.receiveMessage { data, _, _, recvErr in
                    if let recvErr {
                        finish(.failure(recvErr))
                    } else if let data {
                        finish(.success(data))
                    } else {
                        finish(.failure(URLError(.cannotParseResponse)))
                    }
                }
            })

            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(URLError(.timedOut)))
            }
        }
    }

    static func parseCompactIPv4Peers(_ data: Data) -> [PeerEndpoint] {
        var peers: [PeerEndpoint] = []
        let count = data.count / 6
        peers.reserveCapacity(count)
        for i in 0..<count {
            let base = data.startIndex + i * 6
            let ip = "\(data[base]).\(data[base + 1]).\(data[base + 2]).\(data[base + 3])"
            let port = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
            if port > 0 {
                peers.append(PeerEndpoint(host: ip, port: port))
            }
        }
        return peers
    }

    static func parseCompactIPv6Peers(_ data: Data) -> [PeerEndpoint] {
        var peers: [PeerEndpoint] = []
        let count = data.count / 18
        peers.reserveCapacity(count)
        for i in 0..<count {
            let base = data.startIndex + i * 18
            var groups: [String] = []
            for g in 0..<8 {
                let hi = UInt16(data[base + g * 2])
                let lo = UInt16(data[base + g * 2 + 1])
                groups.append(String(format: "%x", (hi << 8) | lo))
            }
            let port = (UInt16(data[base + 16]) << 8) | UInt16(data[base + 17])
            if port > 0 {
                peers.append(PeerEndpoint(host: groups.joined(separator: ":"), port: port))
            }
        }
        return peers
    }

    private func percentEncodeBinary(_ data: Data) -> String {
        data.map { byte -> String in
            let isUnreserved = (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
            if isUnreserved {
                return String(UnicodeScalar(byte))
            }
            return String(format: "%%%02X", byte)
        }.joined()
    }

    private func appendBE(_ value: UInt16, to data: inout Data) {
        var be = value.bigEndian
        data.append(Data(bytes: &be, count: 2))
    }

    private func appendBE(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        data.append(Data(bytes: &be, count: 4))
    }

    private func appendBE(_ value: UInt64, to data: inout Data) {
        var be = value.bigEndian
        data.append(Data(bytes: &be, count: 8))
    }

    private func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        let s = data.startIndex + offset
        return (UInt32(data[s]) << 24)
            | (UInt32(data[s + 1]) << 16)
            | (UInt32(data[s + 2]) << 8)
            | UInt32(data[s + 3])
    }

    private func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readBE32(data, at: offset)) << 32) | UInt64(readBE32(data, at: offset + 4))
    }
}
