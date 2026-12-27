import XCTest
@testable import TVCore

final class AudioEnhancementTests: XCTestCase {
    func testSegmentsCoverTheTrackExactly() {
        XCTAssertEqual(AudioEnhancement.segments(frames: 0).count, 0)
        let one = AudioEnhancement.segments(frames: 1)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one[0].start, 0)
        XCTAssertEqual(one[0].count, 1)
        // An exact multiple runs no extra segment; one frame more runs a second, of one frame.
        let exact = AudioEnhancement.segments(frames: AudioEnhancement.segmentFrames)
        XCTAssertEqual(exact.count, 1)
        XCTAssertEqual(exact[0].count, AudioEnhancement.segmentFrames)
        let over = AudioEnhancement.segments(frames: AudioEnhancement.segmentFrames + 1)
        XCTAssertEqual(over.count, 2)
        XCTAssertEqual(over[1].start, AudioEnhancement.segmentFrames)
        XCTAssertEqual(over[1].count, 1)
        XCTAssertEqual(over.reduce(0) { $0 + $1.count }, AudioEnhancement.segmentFrames + 1)
    }

    func testOnlyLowBitrateLocalMP3sQualify() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // 128 kbps for 100 seconds, and the same length at 320 kbps.
        let low = folder.appending(path: "low.mp3")
        let high = folder.appending(path: "high.mp3")
        let lossless = folder.appending(path: "song.flac")
        try Data(count: 128_000 * 100 / 8).write(to: low)
        try Data(count: 320_000 * 100 / 8).write(to: high)
        try Data(count: 128_000 * 100 / 8).write(to: lossless)
        XCTAssertTrue(AudioEnhancement.worthEnhancing(file: low, duration: 100))
        XCTAssertFalse(AudioEnhancement.worthEnhancing(file: high, duration: 100))
        XCTAssertFalse(AudioEnhancement.worthEnhancing(file: lossless, duration: 100))
        XCTAssertFalse(AudioEnhancement.worthEnhancing(file: low, duration: nil))
        XCTAssertFalse(AudioEnhancement.worthEnhancing(
            file: URL(string: "https://example.com/low.mp3")!, duration: 100))
    }
}
