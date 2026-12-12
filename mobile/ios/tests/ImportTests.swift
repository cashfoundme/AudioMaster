import Foundation
import AVFoundation

@main
struct ImportTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let input = root.appendingPathComponent("input")
        let staging = root.appendingPathComponent("staging")
        try fm.createDirectory(at: input, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let first = input.appendingPathComponent("Track with spaces.m4a")
        let bytes = Data([0, 1, 2, 3])
        try bytes.write(to: first)
        let second = input.appendingPathComponent("Reference.flac")
        try Data([4, 5, 6]).write(to: second)

        let tracks = try AudioImport.stage([first, second], in: staging, limit: 20)
        try require(tracks.map(\.name) == ["Track with spaces.m4a", "Reference.flac"], "Preserve ordered selection and filenames")
        try require(Data(contentsOf: tracks[0].url) == bytes, "Imported copy retains bytes")
        try require(Data(contentsOf: first) == bytes, "Source remains untouched")
        try require(tracks[0].url != first, "Import owns a separate copy")
        let duplicates = try AudioImport.stage([first, first], in: staging, limit: 20)
        try require(duplicates[0].url != duplicates[1].url, "Duplicate names do not collide")
        let before = try fm.contentsOfDirectory(atPath: staging.path).sorted()
        let missing = input.appendingPathComponent("Missing.mp3")
        try expectFailure { _ = try AudioImport.stage([first, missing], in: staging, limit: 20) }
        try require(fm.contentsOfDirectory(atPath: staging.path).sorted() == before, "Failed batch leaves no partial files")
        try expectFailure { _ = try AudioImport.stage([first, second], in: staging, limit: 1) }
        let empty = input.appendingPathComponent("Empty.wav")
        try Data().write(to: empty)
        try expectFailure { _ = try AudioImport.stage([empty], in: staging, limit: 20) }
        try expectFailure { _ = try AudioImport.stage([], in: staging, limit: 20) }
        try require(fm.contentsOfDirectory(atPath: staging.path).sorted() == before, "Rejected selections leave no files")
        let audio = input.appendingPathComponent("Generated.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        do {
            let writer = try AVAudioFile(forWriting: audio, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 248000)!
            buffer.frameLength = 248000
            buffer.floatChannelData![0].initialize(repeating: 0.02, count: Int(buffer.frameLength))
            try writer.write(from: buffer)
        }
        let excerpt = try PreviewAudio.excerpt(audio, in: staging)
        let clip = try AVAudioFile(forReading: excerpt)
        try require(clip.length == 240000, "Preview contains exactly 30 seconds")
        try require(AVAudioFile(forReading: audio).length == 248000, "Preview never truncates original")
        try require(PreviewAudio.excerpt(excerpt, in: staging).pathExtension == "wav", "Preview accepts WAV")
        try require(PreviewAudio.gain(loudness: -10, other: -20) < 0.32, "Attenuate louder side")
        try require(PreviewAudio.gain(loudness: -20, other: -10) == 1, "Do not boost quieter side")
        print("Import and preview tests passed: ordered M4A/FLAC, source preservation, duplicates, atomic failures, limits and empty selections.")
    }

    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw TestFailure(message: message) }
    }
    static func expectFailure(_ body: () throws -> Void) throws {
        do { try body() } catch { return }
        throw TestFailure(message: "Expected import to fail")
    }
    struct TestFailure: Error { let message: String }
}
