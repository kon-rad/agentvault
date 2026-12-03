import XCTest
@testable import AgentVaultCore

final class VoiceActivityBufferTests: XCTestCase {
    func testQuietSpeechReachesRecognitionBeforeAcousticGateAndIncludesPauses() {
        var buffer = VoiceActivityBuffer()
        let quietSpeech = [Float](repeating: 0.005, count: 1600)
        let frame = buffer.process(quietSpeech, rms: 0.005)
        XCTAssertEqual(frame.recognitionSamples, quietSpeech)
        XCTAssertTrue(frame.capturedSamples.isEmpty)
        XCTAssertFalse(buffer.hasDetectedSpeech)
        buffer.recognizeSpeech()
        XCTAssertTrue(buffer.hasDetectedSpeech)
        let silence = [Float](repeating: 0, count: 1600)
        XCTAssertEqual(buffer.process(silence, rms: 0).recognitionSamples, silence)
    }

    func testLongPassiveSilenceIsBoundedAndNeverEmitsAudioOrCommand() {
        var buffer = VoiceActivityBuffer()
        let quiet = [Float](repeating: 0, count: 1600)
        for _ in 0..<36_000 { // One hour of microphone input.
            XCTAssertTrue(buffer.append(quiet, rms: 0).isEmpty)
            XCTAssertLessThanOrEqual(buffer.bufferedSampleCount, 4800)
            XCTAssertFalse(buffer.takeSilenceStop())
        }
        XCTAssertFalse(buffer.hasDetectedSpeech)
    }

    func testSpeechKeepsOnsetAndEmitsOneCommandAfterPause() {
        var buffer = VoiceActivityBuffer(silenceTimeout: 0.5)
        let quiet = [Float](repeating: 0, count: 1600)
        let speech = [Float](repeating: 0.1, count: 1600)
        for _ in 0..<20 { XCTAssertTrue(buffer.append(quiet, rms: 0).isEmpty) }
        XCTAssertTrue(buffer.append(speech, rms: 0.1).isEmpty)
        let onset = buffer.append(speech, rms: 0.1)
        XCTAssertTrue(buffer.hasDetectedSpeech)
        XCTAssertEqual(onset.suffix(3200), speech + speech)
        for _ in 0..<4 {
            _ = buffer.append(quiet, rms: 0)
            XCTAssertFalse(buffer.takeSilenceStop())
        }
        _ = buffer.append(quiet, rms: 0)
        XCTAssertTrue(buffer.takeSilenceStop())
        XCTAssertFalse(buffer.takeSilenceStop())
        XCTAssertTrue(buffer.append(speech, rms: 0.1).isEmpty)
    }

    func testIsolatedClicksDoNotAccumulateIntoSpeech() {
        var buffer = VoiceActivityBuffer()
        let chunk = [Float](repeating: 0, count: 1600)
        for _ in 0..<50 {
            XCTAssertTrue(buffer.append(chunk, rms: 0.1).isEmpty)
            XCTAssertTrue(buffer.append(chunk, rms: 0).isEmpty)
        }
        XCTAssertFalse(buffer.hasDetectedSpeech)
    }

    func testPushToTalkPreservesShortQuietCommands() {
        var buffer = VoiceActivityBuffer(autoStop: false)
        let word = [Float](repeating: 0.01, count: 1600)
        XCTAssertEqual(buffer.append(word, rms: 0.01), word)
        XCTAssertTrue(buffer.hasDetectedSpeech)
        XCTAssertFalse(buffer.takeSilenceStop())
    }

    func testPushToTalkDoesNotAutoSubmitDuringPause() {
        var buffer = VoiceActivityBuffer(autoStop: false)
        let chunk = [Float](repeating: 0, count: 1600)
        _ = buffer.append(chunk, rms: 0.1)
        _ = buffer.append(chunk, rms: 0.1)
        for _ in 0..<100 {
            XCTAssertEqual(buffer.append(chunk, rms: 0).count, chunk.count)
            XCTAssertFalse(buffer.takeSilenceStop())
        }
    }
}
