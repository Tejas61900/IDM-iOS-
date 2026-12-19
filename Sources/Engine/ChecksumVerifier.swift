import Foundation
import CryptoKit

enum ChecksumAlgorithm: String, CaseIterable, Identifiable {
    case sha256 = "SHA-256"
    case md5 = "MD5"

    var id: String { rawValue }
}

struct ChecksumVerifier {
    /// Streams a file in 2 MB autoreleasepool blocks so multi-GB files verify with constant ~2 MB RAM.
    static func computeHash(
        for fileURL: URL,
        algorithm: ChecksumAlgorithm,
        onProgress: (@Sendable (Double) async -> Void)? = nil
    ) async throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let totalBytes = (attrs[.size] as? Int64) ?? 0
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var shaHasher = SHA256()
        var md5Hasher = Insecure.MD5()
        var processed: Int64 = 0
        var lastReported: Int64 = 0
        let reportStep: Int64 = 16 * 1024 * 1024
        var eof = false

        while !eof {
            try Task.checkCancellation()
            var chunkBytes: Int64 = 0
            try autoreleasepool {
                let data = try handle.read(upToCount: 2_097_152) ?? Data()
                if data.isEmpty {
                    eof = true
                } else {
                    switch algorithm {
                    case .sha256:
                        shaHasher.update(data: data)
                    case .md5:
                        md5Hasher.update(data: data)
                    }
                    chunkBytes = Int64(data.count)
                }
            }
            processed += chunkBytes
            if let onProgress, totalBytes > 0, (processed - lastReported) >= reportStep {
                lastReported = processed
                await onProgress(min(0.99, Double(processed) / Double(totalBytes)))
            }
        }

        if let onProgress {
            await onProgress(1.0)
        }

        switch algorithm {
        case .sha256:
            return shaHasher.finalize().map { String(format: "%02x", $0) }.joined()
        case .md5:
            return md5Hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    static func matches(computed: String, expected: String) -> Bool {
        let normalizedComputed = normalize(computed)
        let normalizedExpected = normalize(expected)
        guard !normalizedExpected.isEmpty else { return false }
        return normalizedComputed == normalizedExpected
    }

    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["sha256:", "sha-256:", "md5:"] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
            }
        }
        return s.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
    }
}
