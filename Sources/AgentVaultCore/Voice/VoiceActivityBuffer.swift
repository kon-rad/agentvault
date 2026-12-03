import Foundation

public struct VoiceAudioFrame: Sendable {
    public let recognitionSamples: [Float]
    public let capturedSamples: [Float]
    public let reachedPause: Bool
}

/// Bounded passive monitoring with 300 ms pre-roll. Only utterance audio leaves this buffer.
/// Timing follows audio samples rather than wall-clock scheduling on the microphone thread.
public struct VoiceActivityBuffer: Sendable {
    public private(set) var hasDetectedSpeech = false
    public private(set) var bufferedSampleCount = 0
    private var preRoll: [Float] = []
    private var voicedSeconds = 0.0
    private var silentSeconds = 0.0
    private var didStop = false
    private var pendingStop = false
    private let autoStop: Bool
    private let silenceTimeout: Double
    private let preRollLimit = 4_800

    public init(autoStop: Bool = true, silenceTimeout: Double = VoiceConfig.defaultSilenceTimeoutSeconds) {
        self.autoStop = autoStop
        self.silenceTimeout = min(max(silenceTimeout, 0.5), 5)
    }

    /// Recognition sees the entire stream; only saved command audio passes the volume gate.
    public mutating func process(_ samples: [Float], rms: Float) -> VoiceAudioFrame {
        let captured = append(samples, rms: rms)
        return VoiceAudioFrame(recognitionSamples: samples, capturedSamples: captured,
                               reachedPause: takeSilenceStop())
    }

    public mutating func append(_ samples: [Float], rms: Float) -> [Float] {
        guard !didStop else { return [] }
        // Manual push-to-talk preserves even very short utterances and quiet speech.
        if !autoStop {
            hasDetectedSpeech = true
            return samples
        }
        let seconds = Double(samples.count) / 16_000
        if !hasDetectedSpeech {
            // A short noise burst cannot accumulate across long silent gaps.
            voicedSeconds = rms >= 0.025 ? voicedSeconds + seconds : 0
            if voicedSeconds >= 0.18 {
                hasDetectedSpeech = true
                let prefix = preRoll
                preRoll.removeAll(keepingCapacity: false)
                bufferedSampleCount = 0
                return prefix + samples
            }
            preRoll.append(contentsOf: samples)
            if preRoll.count > preRollLimit { preRoll.removeFirst(preRoll.count - preRollLimit) }
            bufferedSampleCount = preRoll.count
            return []
        }
        if rms >= 0.015 { silentSeconds = 0 } else { silentSeconds += seconds }
        if autoStop && silentSeconds >= silenceTimeout {
            didStop = true
            pendingStop = true
        }
        return samples
    }

    /// Speech recognition can confirm quiet speech that the acoustic gate missed.
    public mutating func recognizeSpeech() {
        hasDetectedSpeech = true
        silentSeconds = 0
        didStop = false
        pendingStop = false
    }

    public mutating func takeSilenceStop() -> Bool {
        defer { pendingStop = false }
        return pendingStop
    }
}
