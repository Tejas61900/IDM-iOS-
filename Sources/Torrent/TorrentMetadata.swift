import Foundation
import CryptoKit

enum TorrentMetadataError: LocalizedError {
    case invalidMagnetURI
    case invalidInfoHash
    case missingInfoDictionary
    case invalidPiecesLength
    case noFilesInTorrent

    var errorDescription: String? {
        switch self {
        case .invalidMagnetURI: return "Invalid magnet URI. Expected magnet:?xt=urn:btih:..."
        case .invalidInfoHash: return "Invalid BitTorrent info-hash (expected 40-char hex or 32-char Base32)."
        case .missingInfoDictionary: return "Torrent file is missing its info dictionary."
        case .invalidPiecesLength: return "Torrent pieces hash table length is not a multiple of 20 bytes."
        case .noFilesInTorrent: return "Torrent contains no downloadable files."
        }
    }
}

struct MagnetLink: Equatable {
    let infoHash: Data
    let infoHashHex: String
    let displayName: String?
    let trackers: [URL]
    let webSeeds: [URL]

    static func parse(_ uriString: String) throws -> MagnetLink {
        let trimmed = uriString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("magnet:?"),
              let components = URLComponents(string: trimmed),
              let queryItems = components.queryItems else {
            throw TorrentMetadataError.invalidMagnetURI
        }

        var infoHash: Data?
        var displayName: String?
        var trackers: [URL] = []
        var webSeeds: [URL] = []
        var seenTrackers = Set<String>()

        for item in queryItems {
            guard let val = item.value, !val.isEmpty else { continue }
            switch item.name.lowercased() {
            case "xt":
                let lower = val.lowercased()
                if lower.hasPrefix("urn:btih:") {
                    let rawHash = String(val.dropFirst("urn:btih:".count))
                    if rawHash.count == 40, let decoded = decodeHex(rawHash) {
                        infoHash = decoded
                    } else if rawHash.count == 32, let decoded = decodeBase32(rawHash) {
                        infoHash = decoded
                    } else {
                        throw TorrentMetadataError.invalidInfoHash
                    }
                }
            case "dn":
                displayName = val.replacingOccurrences(of: "+", with: " ")
            case "tr":
                if let url = URL(string: val), seenTrackers.insert(url.absoluteString).inserted {
                    trackers.append(url)
                }
            case "ws":
                if let url = URL(string: val) {
                    webSeeds.append(url)
                }
            default:
                break
            }
        }

        guard let hash = infoHash, hash.count == 20 else {
            throw TorrentMetadataError.invalidInfoHash
        }

        return MagnetLink(
            infoHash: hash,
            infoHashHex: hash.map { String(format: "%02x", $0) }.joined(),
            displayName: displayName,
            trackers: trackers,
            webSeeds: webSeeds
        )
    }

    static func decodeHex(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }

    static func decodeBase32(_ input: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var lookup: [Character: UInt32] = [:]
        for (i, ch) in alphabet.enumerated() { lookup[ch] = UInt32(i) }

        var buffer: UInt32 = 0
        var bitsLeft = 0
        var out = Data()

        for ch in input.uppercased() {
            if ch == "=" || ch == " " { continue }
            guard let val = lookup[ch] else { return nil }
            buffer = (buffer << 5) | val
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                out.append(UInt8((buffer >> bitsLeft) & 0xFF))
            }
        }
        return out.count == 20 ? out : nil
    }
}

struct TorrentFileEntry: Identifiable, Codable, Equatable {
    let id: Int
    let relativePath: String
    let length: Int64
    let offset: Int64
    var isSelected: Bool

    var endOffset: Int64 { offset + length }
}

struct TorrentFileSpan: Equatable {
    let fileIndex: Int
    let relativePath: String
    let fileOffset: Int64
    let pieceOffset: Int
    let length: Int
}

struct TorrentMetadata: Codable, Equatable {
    let infoHash: Data
    let infoHashHex: String
    let name: String
    let pieceLength: Int
    let pieceHashes: [Data]
    let totalLength: Int64
    let files: [TorrentFileEntry]
    let trackers: [URL]
    let isMultiFile: Bool

    var pieceCount: Int { pieceHashes.count }

    func pieceSize(at index: Int) -> Int {
        guard index >= 0 && index < pieceCount else { return 0 }
        if index == pieceCount - 1 {
            let rem = Int(totalLength % Int64(pieceLength))
            return rem == 0 ? pieceLength : rem
        }
        return pieceLength
    }

    /// Maps a single piece to the exact file(s) and offsets it spans (supports multi-file torrents).
    func fileSpans(forPiece index: Int) -> [TorrentFileSpan] {
        let pSize = pieceSize(at: index)
        guard pSize > 0 else { return [] }
        let pieceStart = Int64(index) * Int64(pieceLength)
        let pieceEnd = pieceStart + Int64(pSize)

        var spans: [TorrentFileSpan] = []
        for file in files {
            guard file.length > 0 else { continue }
            let overlapStart = max(pieceStart, file.offset)
            let overlapEnd = min(pieceEnd, file.endOffset)
            if overlapStart < overlapEnd {
                spans.append(TorrentFileSpan(
                    fileIndex: file.id,
                    relativePath: file.relativePath,
                    fileOffset: overlapStart - file.offset,
                    pieceOffset: Int(overlapStart - pieceStart),
                    length: Int(overlapEnd - overlapStart)
                ))
            }
        }
        return spans
    }

    /// Returns the set of piece indices needed to download all currently selected files.
    func requiredPieceIndices(selectedFileIDs: Set<Int>) -> Set<Int> {
        var needed = Set<Int>()
        guard pieceLength > 0 else { return needed }
        for file in files where selectedFileIDs.contains(file.id) && file.length > 0 {
            let firstPiece = Int(file.offset / Int64(pieceLength))
            let lastPiece = Int((file.endOffset - 1) / Int64(pieceLength))
            for p in firstPiece...min(lastPiece, max(0, pieceCount - 1)) {
                needed.insert(p)
            }
        }
        return needed
    }

    static func parse(torrentData: Data) throws -> TorrentMetadata {
        let decoded = try Bencode.decode(torrentData)
        guard let root = decoded.value.dictValue,
              let infoDict = root["info"]?.dictValue,
              let rawInfoBytes = decoded.rawInfoBytes else {
            throw TorrentMetadataError.missingInfoDictionary
        }

        var trackers: [URL] = []
        var seen = Set<String>()
        if let announce = root["announce"]?.stringValue,
           let url = URL(string: announce),
           seen.insert(url.absoluteString).inserted {
            trackers.append(url)
        }
        if let announceList = root["announce-list"]?.listValue {
            for tier in announceList {
                for entry in tier.listValue ?? [] {
                    if let s = entry.stringValue, let url = URL(string: s), seen.insert(url.absoluteString).inserted {
                        trackers.append(url)
                    }
                }
            }
        }

        return try parseInfoDictionary(infoDict, rawInfoBytes: rawInfoBytes, trackers: trackers)
    }

    static func parseInfoBytes(_ rawInfoBytes: Data, expectedInfoHash: Data? = nil, trackers: [URL] = []) throws -> TorrentMetadata {
        let decoded = try Bencode.decode(rawInfoBytes)
        guard let infoDict = decoded.value.dictValue else {
            throw TorrentMetadataError.missingInfoDictionary
        }
        let meta = try parseInfoDictionary(infoDict, rawInfoBytes: rawInfoBytes, trackers: trackers)
        if let expected = expectedInfoHash, meta.infoHash != expected {
            throw TorrentMetadataError.invalidInfoHash
        }
        return meta
    }

    private static func parseInfoDictionary(
        _ infoDict: [String: BencodeValue],
        rawInfoBytes: Data,
        trackers: [URL]
    ) throws -> TorrentMetadata {
        let digest = Insecure.SHA1.hash(data: rawInfoBytes)
        let infoHash = Data(digest)
        let infoHashHex = infoHash.map { String(format: "%02x", $0) }.joined()

        let rawName = infoDict["name.utf-8"]?.stringValue ?? infoDict["name"]?.stringValue ?? "torrent_\(infoHashHex.prefix(8))"
        let safeName = sanitizePathComponent(rawName)

        guard let pieceLength64 = infoDict["piece length"]?.intValue, pieceLength64 > 0 else {
            throw TorrentMetadataError.missingInfoDictionary
        }
        guard let piecesBlob = infoDict["pieces"]?.dataValue, piecesBlob.count >= 20, piecesBlob.count % 20 == 0 else {
            throw TorrentMetadataError.invalidPiecesLength
        }

        var hashes: [Data] = []
        let count = piecesBlob.count / 20
        hashes.reserveCapacity(count)
        for i in 0..<count {
            let start = piecesBlob.startIndex + i * 20
            hashes.append(piecesBlob.subdata(in: start..<(start + 20)))
        }

        var files: [TorrentFileEntry] = []
        var offset: Int64 = 0
        var isMultiFile = false

        if let multiFiles = infoDict["files"]?.listValue, !multiFiles.isEmpty {
            isMultiFile = true
            for (idx, item) in multiFiles.enumerated() {
                guard let fDict = item.dictValue,
                      let length = fDict["length"]?.intValue, length >= 0 else { continue }
                let pathList = (fDict["path.utf-8"]?.listValue ?? fDict["path"]?.listValue) ?? []
                let components = pathList.compactMap { $0.stringValue }.map { sanitizePathComponent($0) }.filter { !$0.isEmpty }
                let relPath = components.isEmpty ? "file_\(idx)" : components.joined(separator: "/")
                files.append(TorrentFileEntry(
                    id: idx,
                    relativePath: "\(safeName)/\(relPath)",
                    length: length,
                    offset: offset,
                    isSelected: true
                ))
                offset += length
            }
        } else if let singleLength = infoDict["length"]?.intValue, singleLength >= 0 {
            files.append(TorrentFileEntry(
                id: 0,
                relativePath: safeName,
                length: singleLength,
                offset: 0,
                isSelected: true
            ))
            offset = singleLength
        }

        guard !files.isEmpty else {
            throw TorrentMetadataError.noFilesInTorrent
        }

        return TorrentMetadata(
            infoHash: infoHash,
            infoHashHex: infoHashHex,
            name: safeName,
            pieceLength: Int(pieceLength64),
            pieceHashes: hashes,
            totalLength: offset,
            files: files,
            trackers: trackers,
            isMultiFile: isMultiFile
        )
    }

    private static func sanitizePathComponent(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned == "." || cleaned == ".." || cleaned.isEmpty {
            return "item"
        }
        return cleaned
    }
}
