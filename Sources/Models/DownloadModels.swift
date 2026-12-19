import Foundation

enum DownloadStatus: String, Codable, Equatable {
    case queued
    case probing
    case downloading
    case merging
    case paused
    case awaitingRefresh
    case completed
    case failed
}

enum DownloadKind: String, Codable, Equatable {
    case http
    case hls
}

enum FileCategory: String, CaseIterable, Identifiable, Codable {
    case videos = "Videos"
    case audio = "Audio"
    case archives = "Archives"
    case documents = "Documents"
    case other = "Other"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .videos: return "film"
        case .audio: return "music.note"
        case .archives: return "archivebox"
        case .documents: return "doc.richtext"
        case .other: return "doc"
        }
    }

    static func classify(filename: String) -> FileCategory {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mkv", "mov", "m4v", "ts", "webm", "avi", "flv", "wmv", "3gp":
            return .videos
        case "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "wma", "aiff":
            return .audio
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso", "dmg", "ipa", "apk":
            return .archives
        case "pdf", "epub", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "csv", "md", "json":
            return .documents
        default:
            return .other
        }
    }
}

struct ChunkProgress: Identifiable, Codable, Equatable {
    let id: Int
    var startByte: Int64
    var endByte: Int64
    var downloadedBytes: Int64
    var isCompleted: Bool

    var totalBytes: Int64 {
        max(0, endByte - startByte + 1)
    }

    var fraction: Double {
        guard totalBytes > 0 else { return isCompleted ? 1.0 : 0.0 }
        return min(1.0, Double(downloadedBytes) / Double(totalBytes))
    }
}

struct DownloadItem: Identifiable, Codable, Equatable {
    let id: UUID
    var url: URL
    var resolvedURL: URL?
    var filename: String
    var hasCustomFilename: Bool
    var kind: DownloadKind
    var status: DownloadStatus
    var totalBytes: Int64
    var downloadedBytes: Int64
    var speedBytesPerSec: Double
    var mergeProgress: Double?
    var threadCount: Int
    var supportsRange: Bool
    var chunks: [ChunkProgress]
    var hlsTotalSegments: Int
    var hlsCompletedSegments: Int
    var localFilePath: String?
    var referer: String?
    var userAgent: String?
    var cookieHeader: String?
    var errorMessage: String?
    var createdAt: Date

    init(
        id: UUID = UUID(),
        url: URL,
        resolvedURL: URL? = nil,
        filename: String,
        hasCustomFilename: Bool = false,
        kind: DownloadKind = .http,
        status: DownloadStatus = .queued,
        totalBytes: Int64 = -1,
        downloadedBytes: Int64 = 0,
        speedBytesPerSec: Double = 0,
        mergeProgress: Double? = nil,
        threadCount: Int = 32,
        supportsRange: Bool = false,
        chunks: [ChunkProgress] = [],
        hlsTotalSegments: Int = 0,
        hlsCompletedSegments: Int = 0,
        localFilePath: String? = nil,
        referer: String? = nil,
        userAgent: String? = nil,
        cookieHeader: String? = nil,
        errorMessage: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.url = url
        self.resolvedURL = resolvedURL
        self.filename = filename
        self.hasCustomFilename = hasCustomFilename
        self.kind = kind
        self.status = status
        self.totalBytes = totalBytes
        self.downloadedBytes = downloadedBytes
        self.speedBytesPerSec = speedBytesPerSec
        self.mergeProgress = mergeProgress
        self.threadCount = threadCount
        self.supportsRange = supportsRange
        self.chunks = chunks
        self.hlsTotalSegments = hlsTotalSegments
        self.hlsCompletedSegments = hlsCompletedSegments
        self.localFilePath = localFilePath
        self.referer = referer
        self.userAgent = userAgent
        self.cookieHeader = cookieHeader
        self.errorMessage = errorMessage
        self.createdAt = createdAt
    }

    var progress: Double {
        if status == .completed { return 1.0 }
        if status == .merging {
            return min(1.0, max(0.0, mergeProgress ?? 0.0))
        }
        if kind == .hls && hlsTotalSegments > 0 {
            return min(1.0, Double(hlsCompletedSegments) / Double(hlsTotalSegments))
        }
        guard totalBytes > 0 else { return 0.0 }
        return min(1.0, Double(downloadedBytes) / Double(totalBytes))
    }

    var etaSeconds: TimeInterval? {
        guard status == .downloading, totalBytes > 0, speedBytesPerSec > 100 else { return nil }
        let remaining = Double(max(0, totalBytes - downloadedBytes))
        return remaining / speedBytesPerSec
    }
}

struct DetectedMedia: Identifiable, Hashable {
    let id: UUID
    let url: URL
    let title: String
    let mimeType: String
    let isHLS: Bool
    let pageURL: URL?
    let detectedAt: Date

    init(
        id: UUID = UUID(),
        url: URL,
        title: String,
        mimeType: String = "",
        isHLS: Bool = false,
        pageURL: URL? = nil,
        detectedAt: Date = Date()
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.mimeType = mimeType
        self.isHLS = isHLS
        self.pageURL = pageURL
        self.detectedAt = detectedAt
    }
}

struct HLSVariant: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let bandwidth: Int
    let resolution: String?
    let label: String
    let audioURL: URL?
    let audioGroupID: String?

    init(
        url: URL,
        bandwidth: Int,
        resolution: String?,
        label: String,
        audioURL: URL? = nil,
        audioGroupID: String? = nil
    ) {
        self.url = url
        self.bandwidth = bandwidth
        self.resolution = resolution
        self.label = label
        self.audioURL = audioURL
        self.audioGroupID = audioGroupID
    }
}

struct BookmarkItem: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var urlString: String
    var createdAt: Date

    init(id: UUID = UUID(), title: String, urlString: String, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.urlString = urlString
        self.createdAt = createdAt
    }
}

enum CookieFormatter {
    static func header(for cookies: [HTTPCookie], matching url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.path.isEmpty ? "/" : url.path
        let isSecure = url.scheme?.lowercased() == "https"

        let matching = cookies.filter { cookie in
            if cookie.isSecure && !isSecure { return false }
            let domain = cookie.domain.lowercased()
            let domainMatches: Bool
            if domain.hasPrefix(".") {
                let bare = String(domain.dropFirst())
                domainMatches = host == bare || host.hasSuffix(domain)
            } else {
                domainMatches = host == domain || host.hasSuffix(".\(domain)")
            }
            guard domainMatches else { return false }
            return path.hasPrefix(cookie.path) || cookie.path == "/"
        }

        guard !matching.isEmpty else { return nil }
        return matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
}

enum BatchURLParser {
    static func parse(_ raw: String) -> [URL] {
        var seen = Set<String>()
        var results: [URL] = []
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  url.host != nil else { continue }
            let key = url.absoluteString
            if seen.insert(key).inserted {
                results.append(url)
            }
        }
        return results
    }
}

enum Formatters {
    static func bytes(_ count: Int64) -> String {
        if count < 0 { return "Unknown" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: count)
    }

    static func speed(_ bytesPerSec: Double) -> String {
        guard bytesPerSec > 0 else { return "0 KB/s" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return "\(formatter.string(fromByteCount: Int64(bytesPerSec)))/s"
    }

    static func eta(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%dh %02dm", h, m) }
        if m > 0 { return String(format: "%dm %02ds", m, s) }
        return "\(s)s"
    }
}
