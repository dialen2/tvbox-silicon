import AVFoundation
import CryptoKit
import Foundation
import Observation
import OnnxRuntimeC

/// AI audio enhancement for low-bitrate MP3s: the audioreconstruction GAN
/// (https://github.com/rohan-prasen/audioreconstruction, MIT) estimates the high-frequency detail MP3
/// compression threw away. It does not recover the original, and its own benchmark is plain about where it
/// helps: at 128 kbps it puts back high-frequency energy; at 256/320 kbps the MP3 is already closer to the
/// lossless track than the reconstruction is, so those are left alone (`worthEnhancing`).
///
/// The model is about 112 MB, so it never ships in the app and is never fetched silently: Settings › Models
/// downloads it on request, from the maker's GitHub release (the direct link) or the author's CDN once the
/// same file is published there, whichever the listener chose first, the other as a fallback. Either way the
/// bytes are checked against the release manifest's size and SHA-256 before they are kept.
///
/// Enhancement is offline, not a playback effect: the network takes a whole 131072-frame segment (about
/// 3 seconds at 44.1 kHz) at a time on the CPU, which no real-time audio tap can wait for. A downloaded or
/// kept MP3 that qualifies is enhanced in the background while it plays as it is; the enhanced copy, kept
/// beside the other models, is what plays next time. Streams and HLS are not touched: there is no whole
/// file to work on, and the sound tap cannot reach HLS either.
@MainActor @Observable public final class AudioEnhancement {
    public static let shared = AudioEnhancement()
    public nonisolated static let modelID = "audio-reconstructor-v2"
    /// The maker's release: model, config and the manifest that pins their sizes and digests.
    public nonisolated static let directBase = URL(string: "https://github.com/rohan-prasen/audioreconstruction/releases/download/audioreconstructor-v2.0.2/")!
    /// The author's CDN, where the picture models already live; the same three files under `audio/`.
    public nonisolated static let cdnBase = URL(string: "https://download.getmegaportal.com/yingxia/models/v1/audio/")!
    public nonisolated static let segmentFrames = 131_072
    public nonisolated static let sampleRate = 44_100.0

    /// The listener's switch (Settings › Models). Off until asked: the model is large and a song takes a
    /// while to enhance.
    public var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "musicAudioEnhancement") }
        set { UserDefaults.standard.set(newValue, forKey: "musicAudioEnhancement") }
    }

    public private(set) var state: AIUpscaleModels.State = .missing
    /// Songs being enhanced now, by the source file's path, so one is never started twice.
    @ObservationIgnored private var working: Set<String> = []

    public nonisolated static var modelURL: URL {
        AIUpscaleModels.folder.appending(path: modelID + ".onnx")
    }

    public var isReady: Bool { FileManager.default.fileExists(atPath: Self.modelURL.path) }

    public func refresh() {
        if case .downloading = state { return }
        state = isReady ? .ready : .missing
    }

    // MARK: Download

    /// Fetches the model (and its config) from the chosen source first, the other on failure, verifying
    /// size and SHA-256 against that source's `manifest.json`. Nothing is kept from a copy that fails.
    public func download() async {
        guard !isReady else { state = .ready; return }
        state = .downloading(0)
        let preferred = AIUpscaleModels.shared.source
        let bases = preferred == .direct ? [Self.directBase, Self.cdnBase] : [Self.cdnBase, Self.directBase]
        var lastError: Error = AIUpscaleError.download("model.onnx")
        for base in bases {
            do {
                try await Self.fetch(from: base) { done in
                    Task { @MainActor in
                        if case .downloading = self.state { self.state = .downloading(done) }
                    }
                }
                state = .ready
                return
            } catch {
                lastError = error
                Diagnostics.shared.record(.warning, "music", "audio model from \(base.host() ?? "-") failed: \(Diagnostics.describe(error))")
            }
        }
        state = .failed(lastError.localizedDescription)
    }

    public func remove() {
        try? FileManager.default.removeItem(at: Self.modelURL)
        try? FileManager.default.removeItem(at: Self.configURL)
        state = .missing
    }

    private nonisolated static var configURL: URL {
        AIUpscaleModels.folder.appending(path: modelID + ".json")
    }

    private struct Manifest: Decodable {
        struct File: Decodable { let sha256: String; let bytes: Int }
        let files: [String: File]
    }

    private nonisolated static func fetch(from base: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: AIUpscaleModels.folder, withIntermediateDirectories: true)
        let (manifestData, manifestResponse) = try await URLSession.shared.data(
            for: URLRequest(url: base.appending(path: "manifest.json"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
        guard (manifestResponse as? HTTPURLResponse)?.statusCode == 200,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: manifestData),
              let model = manifest.files["model.onnx"] else {
            throw AIUpscaleError.download("manifest.json")
        }
        // Config first, model last: the model file appearing is what "ready" means, so it lands only once
        // everything it needs is already here and verified.
        var wanted: [(name: String, file: Manifest.File, target: URL)] = []
        if let config = manifest.files["config.json"] { wanted.append(("config.json", config, configURL)) }
        wanted.append(("model.onnx", model, modelURL))
        let total = max(1, wanted.reduce(0) { $0 + $1.file.bytes })
        var done = 0
        for item in wanted {
            let (temporary, response) = try await URLSession.shared.download(
                for: URLRequest(url: base.appending(path: item.name), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120))
            defer { try? manager.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AIUpscaleError.download(item.name) }
            let data = try Data(contentsOf: temporary)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard data.count == item.file.bytes, digest == item.file.sha256 else {
                Diagnostics.shared.record(.warning, "music", "\(item.name) from \(base.host() ?? "-"): got \(data.count) bytes sha256 \(digest.prefix(12)), expected \(item.file.bytes) bytes sha256 \(item.file.sha256.prefix(12))")
                throw AIUpscaleError.corrupt(item.name)
            }
            try data.write(to: item.target, options: .atomic)
            done += item.file.bytes
            progress(Double(done) / Double(total))
        }
    }

    // MARK: Which songs

    /// Only a local MP3 whose bitrate leaves something to estimate. The upstream benchmark: 128 kbps gains
    /// high-frequency energy, 256/320 kbps measure worse after reconstruction than before, so the line is
    /// drawn below 192 kbps. Unknown length or size means no guess is made and the song plays as it is.
    public nonisolated static func worthEnhancing(file: URL, duration: Double?) -> Bool {
        guard file.isFileURL, file.pathExtension.lowercased() == "mp3",
              let duration, duration > 0,
              let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0 else { return false }
        let kilobitsPerSecond = Double(size) * 8 / duration / 1000
        return kilobitsPerSecond < 192
    }

    /// Where a source file's enhanced copy lives, keyed by the file itself (path, size, modified date), so
    /// a replaced download is enhanced afresh and a stale copy is never played for it.
    public nonisolated static func enhancedURL(for file: URL) -> URL? {
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        let key = "\(file.path)|\(size)|\(modified.timeIntervalSince1970)"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL.keptFiles.appending(path: "AudioEnhanced", directoryHint: .isDirectory)
            .appending(path: digest + ".caf")
    }

    /// The enhanced copy to play for `file`, when the switch is on and one is already made.
    public func readyCopy(for file: URL, duration: Double?) -> URL? {
        guard enabled, Self.worthEnhancing(file: file, duration: duration),
              let copy = Self.enhancedURL(for: file),
              FileManager.default.fileExists(atPath: copy.path) else { return nil }
        return copy
    }

    /// Starts enhancing `file` in the background when it qualifies and the model is here. The song playing
    /// now is untouched; the copy is for next time. One at a time per file, failures only logged: a song
    /// that could not be enhanced simply plays as it is, every time.
    public func enhanceInBackground(_ file: URL, duration: Double?) {
        guard enabled, isReady, Self.worthEnhancing(file: file, duration: duration),
              let copy = Self.enhancedURL(for: file),
              !FileManager.default.fileExists(atPath: copy.path),
              !working.contains(file.path) else { return }
        working.insert(file.path)
        let model = Self.modelURL, path = file.path
        Task.detached(priority: .utility) {
            do {
                try Self.enhance(file, to: copy, model: model)
                Diagnostics.shared.record(.info, "music", "enhanced \(file.lastPathComponent) for next play")
            } catch {
                Diagnostics.shared.record(.warning, "music", "enhancing \(file.lastPathComponent) failed: \(Diagnostics.describe(error))")
            }
            await MainActor.run { AudioEnhancement.shared.working.remove(path) }
        }
    }

    // MARK: The network

    /// How a track is cut for the model: contiguous segments, only the last padded, output truncated back
    /// to the track's frames. Pure, so the boundary cases are tested without the model.
    public nonisolated static func segments(frames: Int) -> [(start: Int, count: Int)] {
        guard frames > 0 else { return [] }
        return stride(from: 0, to: frames, by: segmentFrames).map {
            (start: $0, count: min(segmentFrames, frames - $0))
        }
    }

    /// Decodes `file` to stereo 44.1 kHz, peak-normalises the whole track (the level is restored after,
    /// as upstream 2.0.2 does), runs each segment through the model and writes the result to `copy`
    /// atomically: a half-written copy is never played.
    nonisolated static func enhance(_ file: URL, to copy: URL, model: URL) throws {
        var samples = try decode(file)  // interleaved stereo, 44.1 kHz
        let frames = samples.count / 2
        guard frames > 0 else { throw AIUpscaleError.model(L10n.text("This song could not be read.")) }
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 0 else { throw AIUpscaleError.model(L10n.text("This song could not be read.")) }
        for index in samples.indices { samples[index] /= peak }

        var message = [CChar](repeating: 0, count: 512)
        guard let opened = YXImageModelOpen(model.path, Int32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount - 2))), &message, message.count) else {
            throw failure(message)
        }
        defer { YXImageModelClose(opened) }

        var output = [Float](repeating: 0, count: samples.count)
        var input = [Float](repeating: 0, count: 2 * segmentFrames)
        var enhanced = [Float](repeating: 0, count: 2 * segmentFrames)
        for segment in segments(frames: frames) {
            try Task.checkCancellation()
            // Deinterleave into the model's [1, 2, frames]; the last segment's tail stays zero.
            for channel in 0..<2 {
                for frame in 0..<segmentFrames {
                    input[channel * segmentFrames + frame] = frame < segment.count
                        ? samples[(segment.start + frame) * 2 + channel] : 0
                }
            }
            let failed = YXAudioModelRun(opened, "audio", &input, "audio_out", &enhanced, Int64(segmentFrames), &message, message.count)
            guard failed == 0 else { throw failure(message) }
            for frame in 0..<segment.count {
                for channel in 0..<2 {
                    let value = enhanced[channel * segmentFrames + frame] * peak
                    output[(segment.start + frame) * 2 + channel] = min(1, max(-1, value))
                }
            }
        }
        try write(output, to: copy)
    }

    private nonisolated static func failure(_ message: [CChar]) -> Error {
        let text = String(decoding: message.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        Diagnostics.shared.record(.warning, "music", "audio model failed: \(text)")
        return AIUpscaleError.model(L10n.text("This song could not be enhanced on this device."))
    }

    /// The whole file as interleaved stereo float at 44.1 kHz, whatever it was recorded as: mono is
    /// duplicated, extra channels dropped, as the reference preparation does.
    private nonisolated static func decode(_ file: URL) throws -> [Float] {
        let source = try AVAudioFile(forReading: file)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: true),
              let converter = AVAudioConverter(from: source.processingFormat, to: format) else {
            throw AIUpscaleError.model(L10n.text("This song could not be read."))
        }
        var samples: [Float] = []
        let capacity: AVAudioFrameCount = 65_536
        while true {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { break }
            var readError: Error?
            let status = converter.convert(to: buffer, error: &readError) { _, outStatus in
                guard let chunk = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: capacity) else {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try source.read(into: chunk)
                } catch {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if chunk.frameLength == 0 { outStatus.pointee = .endOfStream; return nil }
                outStatus.pointee = .haveData
                return chunk
            }
            if let readError { throw readError }
            if buffer.frameLength > 0, let channels = buffer.floatChannelData {
                samples.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength) * 2))
            }
            if status == .endOfStream || status == .error { break }
        }
        return samples
    }

    private nonisolated static func write(_ samples: [Float], to copy: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = copy.deletingLastPathComponent().appending(path: UUID().uuidString + ".caf")
        defer { try? manager.removeItem(at: staging) }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: true) else {
            throw AIUpscaleError.model(L10n.text("This song could not be enhanced on this device."))
        }
        let frames = AVAudioFrameCount(samples.count / 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let channels = buffer.floatChannelData else {
            throw AIUpscaleError.model(L10n.text("This song could not be enhanced on this device."))
        }
        buffer.frameLength = frames
        samples.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress!, count: samples.count) }
        let target = try AVAudioFile(forWriting: staging, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: true)
        try target.write(from: buffer)
        try? manager.removeItem(at: copy)
        try manager.moveItem(at: staging, to: copy)
    }
}
