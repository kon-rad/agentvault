#if os(macOS)
import AVFoundation
import ArgoSpeech
import XCTest
@testable import AgentVaultCore

private actor TranscriptProbe {
    var words = ""
    func update(_ text: String) { words = text }
}

final class LiveSpeechIntegrationTests: XCTestCase {
    /// Explicit local opt-in: real Apple assets and a caller-provided speech fixture are required.
    func testAppleStreamingEmitsWordsBeforeInputFinishes() async throws {
        guard let path = ProcessInfo.processInfo.environment["AGENTVAULT_LIVE_SPEECH_FIXTURE"] else {
            throw XCTSkip("Set AGENTVAULT_LIVE_SPEECH_FIXTURE to test actual on-device recognition")
        }
        let config = VoiceConfig()
        let profile = VoiceSTTBridge.buildContextProfile(locale: config.sttLocale, projects: [], machines: [], machineAliases: [:])
        let candidate = await VoiceSTTBridge.startLiveStreamIfSupported(config: config, profile: profile)
        let stream = try XCTUnwrap(candidate, "Apple streaming could not start on this host")
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        XCTAssertEqual(file.processingFormat.sampleRate, 16000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        let original = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let peakRMS = stride(from: 0, to: original.count, by: 1024).map { offset -> Float in
            let chunk = original[offset..<min(offset + 1024, original.count)]
            return sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count))
        }.max() ?? 1
        // Below the old 0.025 gate for every chunk, while still real intelligible speech.
        let samples = original.map { $0 * (0.005 / max(peakRMS, 0.0001)) }
        var activity = VoiceActivityBuffer()
        let probe = TranscriptProbe()
        let consumer = Task {
            for try await result in stream.results { await probe.update(result.correctedText) }
        }
        // Feed the same quiet PCM and silence that the recorder forwards, in audio-time order.
        for offset in stride(from: 0, to: samples.count, by: 1024) {
            let chunk = Array(samples[offset..<min(offset + 1024, samples.count)])
            let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count))
            XCTAssertLessThan(rms, 0.025)
            let frame = activity.process(chunk, rms: rms)
            if !frame.recognitionSamples.isEmpty {
                try await stream.feed(samples: frame.recognitionSamples, sampleRate: 16000)
            }
            try await Task.sleep(for: .milliseconds(64))
        }
        for _ in 0..<40 {
            try await stream.feed(samples: [Float](repeating: 0, count: 1024), sampleRate: 16000)
            try await Task.sleep(for: .milliseconds(64))
        }
        let liveWords = await probe.words
        try await stream.finish()
        try await consumer.value
        XCTAssertTrue(liveWords.lowercased().contains("timeline"), "No live words before finish: \(liveWords)")
    }
}
#endif
