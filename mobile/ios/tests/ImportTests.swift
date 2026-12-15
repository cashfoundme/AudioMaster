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
        let measured = input.appendingPathComponent("Two amplitudes.wav")
        do {
            let writer = try AVAudioFile(forWriting: measured, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000)!
            buffer.frameLength = 16000
            let data = buffer.floatChannelData![0]
            data.initialize(repeating: 0.25, count: 8000)
            data.advanced(by: 8000).initialize(repeating: 0.5, count: 8000)
            try writer.write(from: buffer)
        }
        let wave = try WaveformEnvelope.read(measured, count: 2)
        try require(wave.bins.count == 2 && wave.duration == 2, "Full waveform duration and bin count")
        try require(abs((wave.bin(at: 0.5).peakDB ?? 0) + 12.0412) < 0.01, "First segment peak")
        try require(abs((wave.bin(at: 1.5).rmsDB ?? 0) + 6.0206) < 0.01, "Second segment RMS")
        try require(wave.bin(at: -2).peak == wave.bins[0].peak && wave.bin(at: 3).peak == wave.bins[1].peak, "Scrub bounds")
        try require(WaveformEnvelope.timestamp(65.5) == "1:05.5", "Timestamp formatting")
        try require(AnalysisPresentation.meaning("PLR", 14.3).contains("14.3"), "PLR explains actual value")
        try require(AnalysisPresentation.meaning("True peak", 0.6).contains("clipping is possible"), "Positive true-peak warning")
        try require(AnalysisPresentation.meaning("RMS", .nan) == "Measurement unavailable.", "Missing metric")
        try require(AnalysisPresentation.completedMaster(state: "complete", outputCount: 2), "Album completion")
        try require(!AnalysisPresentation.completedMaster(state: "complete", outputCount: 0), "Analysis must not navigate to mastering results")
        try require(!AnalysisPresentation.completedMaster(state: "failed", outputCount: 1), "Partial failure must not navigate to success")
        try require(StudioStage.analyze.afterMasterCompletion(false) == .analyze, "Analysis stays in studio")
        try require(StudioStage.master.afterMasterCompletion(false) == .master, "Preview or failed render stays in mastering")
        try require(StudioStage.master.afterMasterCompletion(true) == .complete, "Master delivery advances to results")
        try require(StudioStage.complete.afterMasterCompletion(false) == .analyze, "New project resets completed stage")
        var monitor = SourceMonitor(gain: 0.4)
        try require(abs(monitor.audibleGain - 0.4) < 0.001, "Monitor level")
        monitor.muted = true
        try require(monitor.audibleGain == 0 && monitor.gain == 0.4, "Mute retains gain")
        monitor.muted = false
        try require(abs(monitor.audibleGain - 0.4) < 0.001, "Unmute restores gain")
        try require(SourceMonitor(gain: 2).audibleGain == 1, "Monitor never boosts source")
        try require(StudioTransport.clampedTime(-10, duration: 30) == 0, "Skip clamps to start")
        try require(StudioTransport.clampedTime(31, duration: 30) == 30, "Skip clamps to end")
        try require(StudioTransport.clampedTime(.nan, duration: 30) == 0, "Non-finite seek rejected")
        // Mirror the Mac's median, bounded source offset, manual offset, and final clamp.
        let base = MasteringGuidance.albumBase(source: -8.64, allSources: [-8.64, -15.05], target: -12, limit: 0.5)!
        try require(base == -11.5, "Louder source receives upper offset")
        let quiet = MasteringGuidance.albumBase(source: -15.05, allSources: [-8.64, -15.05], target: -12, limit: 0.5)!
        try require(quiet == -12.5, "Quieter source receives lower offset")
        try require(MasteringGuidance.assignedTarget(base: -23.5, manualOffset: -3) == -24, "Final target clamps like Mac")
        try require(MasteringGuidance.albumBase(source: -15, allSources: [-15, .nan], target: -12, limit: 1) == nil, "Incomplete album analysis")
        let attenuation = MasteringGuidance.advice(source: -8.64, peak: -0.5, assigned: -11.5)!
        try require(abs(attenuation.suggestedGain + 2.86) < 0.001 && !attenuation.constrained, "Attenuation uses measured source")
        let amplification = MasteringGuidance.advice(source: -15.05, peak: -6, assigned: -12.5)!
        try require(abs(amplification.suggestedGain - 2.55) < 0.001 && !amplification.constrained, "Amplification within headroom")
        let constrained = MasteringGuidance.advice(source: -15.05, peak: -3, assigned: -12.5)!
        try require(constrained.suggestedGain == 1 && constrained.constrained, "Peak headroom limits recommendation")
        try require(MasteringGuidance.advice(source: -24, peak: -18, assigned: -12)?.suggestedGain == 6, "Advisory maximum gain")
        try require(MasteringGuidance.advice(source: -12, peak: 1, assigned: -12)?.suggestedGain == -3, "Over-ceiling source suggests attenuation")
        try require(MasteringGuidance.advice(source: .nan, peak: -3, assigned: -12) == nil, "No fabricated recommendation")
        try require(MasteringGuidance.applicableValue(-14.05, step: 0.5, range: MasteringGuidance.targetRange) == -14.5, "Round recommendations toward quieter target")
        try require(MasteringGuidance.applicableValue(-25, step: 0.5, range: MasteringGuidance.targetRange) == nil, "Do not apply unattainable target")
        struct QueueTrack: Identifiable {
            let id: String
            let available: Bool
        }
        let queue = [QueueTrack(id: "history", available: true),
                     QueueTrack(id: "now", available: true),
                     QueueTrack(id: "a", available: true),
                     QueueTrack(id: "b", available: false),
                     QueueTrack(id: "c", available: true)]
        let upcoming = LibraryQueueOrder.upcoming(queue, current: "now")
        try require(upcoming.map(\.id) == ["a", "b", "c"], "Up next excludes current and history")
        let moved = LibraryQueueOrder.moving(upcoming, from: IndexSet(integer: 0), to: 3)
        try require(moved.map(\.id) == ["b", "c", "a"], "Reorder upcoming with native move semantics")
        let removed = LibraryQueueOrder.removing(moved, at: IndexSet(integer: 0))
        let replaced = LibraryQueueOrder.replacingUpcoming(queue, current: "now", with: removed)
        try require(replaced.map(\.id) == ["history", "now", "c", "a"], "Queue edits preserve current track and history")
        try require(LibraryQueueOrder.replacingUpcoming(queue, current: "now", with: []).map(\.id) == ["history", "now"], "Clear up next keeps current audio")
        try require(LibraryQueueOrder.adjacent(queue, current: "a", direction: 1, available: \.available)?.id == "c", "Skip unavailable tracks")
        try require(LibraryQueueOrder.adjacent(queue, current: "c", direction: -1, available: \.available)?.id == "a", "Previous skips unavailable tracks")
        try require(LibraryQueueOrder.adjacent(queue, current: "c", direction: 1, available: \.available) == nil, "Queue ends without looping")
        print("Library queue tests passed: history, reordering, removal, clear and unavailable tracks.")
        print("Mastering guidance tests passed: album target parity, headroom, gain caps, safe application and missing analysis.")
        print("Studio phase and monitor tests passed.")
        print("Analysis presentation tests passed: measured waveform, scrub bounds, interpretations, completion routing.")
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
