import Foundation
import AVFoundation

enum AnalysisPresentation {
    static func completedMaster(state: String, outputCount: Int) -> Bool {
        state == "complete" && outputCount > 0
    }

    static func explanation(_ label: String) -> String {
        switch label {
        case "LUFS Integrated": return "Perceived loudness averaged across the track. Compare this with your assigned target; louder is not necessarily better."
        case "True peak": return "Estimated maximum level between digital samples, in dBTP. Encoding can introduce additional peaks."
        case "LUFS short-term": return "Highest loudness measured over a three-second window."
        case "RMS": return "Root mean square of sample amplitudes: average signal energy in dBFS, not perceived loudness."
        case "Dynamic range": return "Difference between the loudest and quietest deciles of non-silent half-second RMS windows."
        case "LRA": return "Loudness range: variation in short-term loudness after gating. It describes changes across the song, not peak headroom."
        case "PLR": return "Peak-to-loudness ratio: true peak minus integrated loudness. A larger gap generally leaves more room for transients relative to average loudness."
        case "Stereo width": return "Ratio of side to mid RMS amplitude, expressed as a percentage. This is not the percentage of sound in stereo."
        case "Peak": return "Highest decoded sample amplitude in dBFS. Unlike true peak, it does not estimate levels between samples."
        case "Correlation": return "Similarity between left and right channels, from −1 (opposed) to +1 (aligned). Mono is reported as +1."
        case "Momentary LUFS": return "Highest loudness measured over a 400 ms window."
        default: return "Measured track statistic."
        }
    }

    static func meaning(_ label: String, _ value: Double, target: Double? = nil) -> String {
        guard value.isFinite else { return "Measurement unavailable." }
        let v = String(format: "%.1f", value)
        switch label {
        case "LUFS Integrated":
            if let target, target.isFinite {
                let difference = value - target
                let gap = String(format: "%.1f", abs(difference))
                return abs(difference) < 0.05 ? "At \(v) LUFS, this matches your assigned target." : "At \(v) LUFS, this is \(gap) LU \(difference > 0 ? "above" : "below") your assigned target. A target is not a quality score."
            }
            return "At \(v) LUFS, this is the average perceived loudness across your track. Compare with the intended listening level."
        case "LUFS short-term", "Momentary LUFS":
            return "At \(v) LUFS, a less negative reading would be louder. Consider the genre and your loudness target."
        case "True peak", "Peak":
            let unit = label == "True peak" ? "dBTP" : "dBFS"
            if value > 0 { return "\(v) \(unit) exceeds full scale; clipping is possible when rendered or encoded." }
            return "\(v) \(unit) leaves \(String(format: "%.1f", abs(value))) dB below full scale."
        case "RMS": return "At \(v) dBFS, the RMS amplitude is about \(String(format: "%.1f", pow(10, value / 20) * 100))% of full scale. This measures signal energy, not perceived loudness."
        case "Dynamic range", "LRA": return "A spread of \(v) \(label == "LRA" ? "LU" : "dB") reflects the measured variation; larger values generally mean more contrast. A zero can also indicate insufficient measurable material."
        case "PLR": return "Your peaks sit about \(v) dB above integrated loudness. \(value < 8 ? "A relatively small gap can suggest dense or limited audio." : value > 12 ? "A relatively large gap can suggest more transient contrast." : "This gap sits between dense and highly transient material.") Genre and arrangement matter."
        case "Stereo width":
            return value > 100 ? "\(v)% means side RMS exceeds mid RMS; check mono compatibility." : "\(v)% means side RMS is \(v)% of mid RMS. Lower values indicate a more centered image."
        case "Correlation":
            return value < 0 ? "\(v) indicates opposing channel content; check for cancellation in mono." : value >= 0.8 ? "\(v) indicates strongly aligned channels; the image may be narrow or mono." : "\(v) indicates less similar channels; listen in mono to check compatibility."
        default: return v
        }
    }
}

struct WaveformBin: Sendable {
    let peak: Double
    let rms: Double
    var peakDB: Double? { peak > 0 ? 20 * log10(peak) : nil }
    var rmsDB: Double? { rms > 0 ? 20 * log10(rms) : nil }
}

struct WaveformEnvelope: Sendable {
    let bins: [WaveformBin]
    let duration: Double
    let sampleRate: Double
    let channels: Int

    func bin(at seconds: Double) -> WaveformBin {
        let fraction = seconds.isFinite ? min(1, max(0, seconds / duration)) : 0
        return bins[min(bins.count - 1, Int(fraction * Double(bins.count)))]
    }

    static func timestamp(_ seconds: Double) -> String {
        let tenths = Int(max(0, seconds.isFinite ? seconds : 0) * 10)
        return String(format: "%d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
    }

    // Sequential bounded buffers; each bar measures the entire corresponding
    // interval, across all channels, rather than a sparse sample of that interval.
    static func read(_ url: URL, count: Int = 360) throws -> WaveformEnvelope {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let length = file.length
        let rate = file.processingFormat.sampleRate
        let channels = Int(file.processingFormat.channelCount)
        guard length > 0, rate.isFinite, rate > 0, channels > 0, count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let n = Int(min(Int64(count), length))
        var bins: [WaveformBin] = []
        for i in 0..<n {
            try Task.checkCancellation()
            let end = length / Int64(n) * Int64(i + 1) + (length % Int64(n)) * Int64(i + 1) / Int64(n)
            var peak = 0.0, squares = 0.0, samples = 0.0
            while file.framePosition < end {
                try Task.checkCancellation()
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(8192, end - file.framePosition)))
                guard buffer.frameLength > 0, let data = buffer.floatChannelData else { break }
                for ch in 0..<channels {
                    for f in 0..<Int(buffer.frameLength) {
                        let x = Double(data[ch][f])
                        if x.isFinite { peak = max(peak, abs(x)); squares += x * x; samples += 1 }
                    }
                }
            }
            guard samples > 0 else { throw CocoaError(.fileReadCorruptFile) }
            bins.append(WaveformBin(peak: peak, rms: sqrt(squares / samples)))
        }
        return WaveformEnvelope(bins: bins, duration: Double(length) / rate, sampleRate: rate, channels: channels)
    }
}

/// Stable phases for the Workspace; preview/analysis completion is not delivery.
enum StudioStage: String, CaseIterable, Hashable {
    case analyze = "Analyze"
    case master = "Master"
    case complete = "Complete"

    func afterMasterCompletion(_ hasCompletedMaster: Bool) -> StudioStage {
        if hasCompletedMaster { return .complete }
        return self == .complete ? .analyze : self
    }
}

/// Audition-only gain, independent of mastering and level-matched comparison.
struct SourceMonitor: Equatable {
    var gain: Double = 1
    var muted = false
    var repeatTrack = false
    var audibleGain: Float { muted ? 0 : Float(min(1, max(0, gain.isFinite ? gain : 1))) }
}

enum StudioTransport {
    static func clampedTime(_ time: Double, duration: Double) -> Double {
        guard time.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(duration, max(0, time))
    }
}


/// Advisory only: mirrors the existing Mac album target contract. No DSP, API
/// key or network request; rendered audio is still measured by the Mac.
enum MasteringGuidance {
    // BEGIN GENERATED CORE RANGES
    static let targetRange = -24.0 ... -5.0
    static let relativeRange = 0.0 ... 3.0
    static let manualRange = -3.0 ... 3.0
    // END GENERATED CORE RANGES
    static let balancedTarget = -12.0
    static let balancedOffset = 1.0
    static let advisoryCeiling = -2.0
    static let advisoryMaximumBoost = 6.0

    struct TrackAdvice {
        let source: Double
        let assigned: Double
        let requestedGain: Double
        let headroom: Double
        let suggestedGain: Double
        let suggestedTarget: Double
        var constrained: Bool { suggestedGain < requestedGain - 0.005 }
        var direction: String {
            if requestedGain < -0.05 { return "Attenuation recommended" }
            if requestedGain > 0.05 { return "Amplification recommended" }
            return "Near your target"
        }
    }

    static func albumBase(source: Double, allSources: [Double], target: Double, limit: Double) -> Double? {
        guard source.isFinite, targetRange.contains(target), relativeRange.contains(limit),
              allSources.count >= 2, allSources.allSatisfy({ $0.isFinite }) else { return nil }
        let values = allSources.sorted()
        let middle = values.count / 2
        let median = values.count % 2 == 0 ? (values[middle - 1] + values[middle]) / 2 : values[middle]
        return target + min(limit, max(-limit, source - median))
    }

    static func assignedTarget(base: Double, manualOffset: Double) -> Double {
        min(targetRange.upperBound, max(targetRange.lowerBound, base + manualOffset))
    }

    static func advice(source: Double?, peak: Double?, assigned: Double) -> TrackAdvice? {
        guard let source, let peak, source.isFinite, peak.isFinite, targetRange.contains(assigned) else { return nil }
        let requested = assigned - source
        let headroom = advisoryCeiling - peak
        let suggested = min(requested, advisoryMaximumBoost, headroom)
        return TrackAdvice(source: source, assigned: assigned, requestedGain: requested, headroom: headroom,
                           suggestedGain: suggested, suggestedTarget: source + suggested)
    }

    /// Round down, never toward an unsafe louder value. An unattainable
    /// recommendation remains advisory rather than silently clamping upward.
    static func applicableValue(_ value: Double, step: Double, range: ClosedRange<Double>) -> Double? {
        guard value.isFinite, step.isFinite, step > 0 else { return nil }
        let rounded = floor((value + 1e-9) / step) * step
        return range.contains(rounded) ? rounded : nil
    }
}
