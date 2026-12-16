import Foundation
import AVFoundation
import UIKit

/// Keeps active 32-thread downloads alive when the user switches apps or locks the iPhone.
/// Uses a silent, mix-with-others audio session (zero audible output, never interrupts music)
/// paired with a UIKit background task assertion.
@MainActor
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()

    private var audioPlayer: AVAudioPlayer?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var isActive = false

    private init() {}

    func setActive(_ active: Bool) {
        if active {
            start()
        } else {
            stop()
        }
    }

    private func start() {
        guard !isActive else { return }
        isActive = true

        if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "IDMiOSDownloads") { [weak self] in
                Task { @MainActor in
                    self?.endBackgroundTask()
                }
            }
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            if audioPlayer == nil {
                let silentWav = Self.makeSilentWAVData(durationSeconds: 1, sampleRate: 8000)
                let player = try AVAudioPlayer(data: silentWav)
                player.numberOfLoops = -1
                player.volume = 0.0
                player.prepareToPlay()
                audioPlayer = player
            }
            audioPlayer?.play()
        } catch {
            // Fall back to standard background task if audio session cannot activate
        }
    }

    private func stop() {
        guard isActive else { return }
        isActive = false
        audioPlayer?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    /// Generates a minimal valid PCM 16-bit mono silent WAV in memory (no bundled audio file needed).
    private static func makeSilentWAVData(durationSeconds: Int, sampleRate: Int) -> Data {
        let numSamples = durationSeconds * sampleRate
        let dataSize = UInt32(numSamples * 2)
        let chunkSize = UInt32(36 + dataSize)

        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        wav.append(littleEndian: chunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.append(littleEndian: UInt32(16))        // PCM subchunk size
        wav.append(littleEndian: UInt16(1))         // PCM format
        wav.append(littleEndian: UInt16(1))         // Mono
        wav.append(littleEndian: UInt32(sampleRate))
        wav.append(littleEndian: UInt32(sampleRate * 2)) // ByteRate
        wav.append(littleEndian: UInt16(2))         // BlockAlign
        wav.append(littleEndian: UInt16(16))        // BitsPerSample
        wav.append(contentsOf: "data".utf8)
        wav.append(littleEndian: dataSize)
        wav.append(Data(count: Int(dataSize)))      // All-zero silent PCM samples
        return wav
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
