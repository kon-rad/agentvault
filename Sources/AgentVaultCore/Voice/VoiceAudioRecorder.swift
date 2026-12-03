import AVFoundation
import Foundation

public enum VoiceAudioRecorderError: Error, LocalizedError, Sendable {
    case permissionDenied
    case audioEngineFailed(String)
    case noAudioCaptured

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Microphone access denied. Enable AgentVault in System Settings → Privacy & Security → Microphone."
        case .audioEngineFailed(let msg):
            return "Audio capture failed: \(msg)"
        case .noAudioCaptured:
            return "No speech audio was captured."
        }
    }
}

public struct RecordedAudioCapture: Sendable {
    public let wavURL: URL
    public let durationMs: Int
    public let sampleCount: Int
}

/// Captures 16 kHz mono Float PCM from the Mac microphone, computes live RMS levels for the HUD,
/// and supports silence auto-stop (VAD).
public final class VoiceAudioRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var samples: [Float] = []
    private var isRecording = false
    private var startTime: Date?

    // VAD state
    private var autoStopEnabled: Bool = true
    private var silenceTimeoutSeconds: Double = 1.4
    private var speechDetectedAccumulated: Double = 0
    private var hasDetectedSpeech: Bool = false
    private var silenceStartedAt: Date?
    private var didTriggerSilenceStop: Bool = false

    private let speechRmsThreshold: Float = 0.025
    private let silenceRmsThreshold: Float = 0.015
    private let minSpeechSeconds: Double = 0.18
    private var lastLevelEmitTime: CFAbsoluteTime = 0

    public init() {}

    deinit {
        cancel()
    }

    public static func requestMicrophonePermission() async -> Bool {
        #if os(visionOS) || os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #else
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
        #endif
    }

    public func start(
        autoStopOnSilence: Bool,
        silenceTimeoutSeconds: Double,
        onLevel: @escaping @Sendable (Float) -> Void,
        onPCMChunk: (@Sendable ([Float], Int) -> Void)? = nil,
        onSilenceAutoStop: @escaping @Sendable () -> Void
    ) throws {
        lock.lock()
        if isRecording {
            lock.unlock()
            return
        }
        samples.removeAll(keepingCapacity: true)
        self.autoStopEnabled = autoStopOnSilence
        self.silenceTimeoutSeconds = min(max(silenceTimeoutSeconds, 0.5), 5.0)
        self.speechDetectedAccumulated = 0
        self.hasDetectedSpeech = false
        self.silenceStartedAt = nil
        self.didTriggerSilenceStop = false
        self.startTime = Date()
        self.lastLevelEmitTime = 0

        #if os(visionOS) || os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            lock.unlock()
            throw VoiceAudioRecorderError.audioEngineFailed("Audio session setup failed: \(error.localizedDescription)")
        }
        #endif

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            lock.unlock()
            throw VoiceAudioRecorderError.audioEngineFailed("No active audio input device.")
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            lock.unlock()
            throw VoiceAudioRecorderError.audioEngineFailed("Unable to configure 16 kHz audio converter.")
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.processIncomingBuffer(
                buffer,
                inputFormat: inputFormat,
                targetFormat: targetFormat,
                converter: converter,
                onLevel: onLevel,
                onPCMChunk: onPCMChunk,
                onSilenceAutoStop: onSilenceAutoStop
            )
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            lock.unlock()
            throw VoiceAudioRecorderError.audioEngineFailed(error.localizedDescription)
        }

        self.engine = audioEngine
        self.isRecording = true
        lock.unlock()
    }

    public func stop() throws -> RecordedAudioCapture {
        lock.lock()
        let activeEngine = engine
        engine = nil
        isRecording = false
        let captured = samples
        samples.removeAll(keepingCapacity: false)
        let started = startTime
        startTime = nil
        lock.unlock()

        if let activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
        }

        guard !captured.isEmpty else {
            throw VoiceAudioRecorderError.noAudioCaptured
        }

        let durationMs = started.map { Int(Date().timeIntervalSince($0) * 1000) }
            ?? Int(Double(captured.count) / 16.0)
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentvault-voice-\(UUID().uuidString).wav")
        try Self.writeWAV(samples: captured, sampleRate: 16_000, to: wavURL)
        return RecordedAudioCapture(wavURL: wavURL, durationMs: max(1, durationMs), sampleCount: captured.count)
    }

    public func cancel() {
        lock.lock()
        let activeEngine = engine
        engine = nil
        isRecording = false
        samples.removeAll(keepingCapacity: false)
        startTime = nil
        lock.unlock()

        if let activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
        }
    }

    // MARK: - Internal Audio Processing

    private func processIncomingBuffer(
        _ buffer: AVAudioPCMBuffer,
        inputFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter,
        onLevel: @escaping @Sendable (Float) -> Void,
        onPCMChunk: (@Sendable ([Float], Int) -> Void)?,
        onSilenceAutoStop: @escaping @Sendable () -> Void
    ) {
        let ratio = targetFormat.sampleRate / max(inputFormat.sampleRate, 1)
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        var supplied = false
        var err: NSError?
        let status = converter.convert(to: converted, error: &err) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard err == nil, status != .error,
              let channel = converted.floatChannelData?[0],
              converted.frameLength > 0 else { return }

        let count = Int(converted.frameLength)
        let chunk = Array(UnsafeBufferPointer(start: channel, count: count))

        var sumSq: Float = 0
        for s in chunk { sumSq += s * s }
        let rms = sqrt(sumSq / Float(max(count, 1)))
        // Normalize RMS into [0, 1] with gentle boost for quiet speech
        let normalizedLevel = min(max(rms * 8.5, 0.0), 1.0)
        let chunkDuration = Double(count) / 16_000.0

        var shouldEmitLevel = false
        var shouldAutoStop = false
        let nowCFA = CFAbsoluteTimeGetCurrent()

        lock.lock()
        if isRecording {
            samples.append(contentsOf: chunk)
            if nowCFA - lastLevelEmitTime >= (1.0 / 30.0) {
                lastLevelEmitTime = nowCFA
                shouldEmitLevel = true
            }

            if autoStopEnabled && !didTriggerSilenceStop {
                if rms >= speechRmsThreshold {
                    speechDetectedAccumulated += chunkDuration
                    if speechDetectedAccumulated >= minSpeechSeconds {
                        hasDetectedSpeech = true
                    }
                    silenceStartedAt = nil
                } else if hasDetectedSpeech && rms < silenceRmsThreshold {
                    if let silenceStart = silenceStartedAt {
                        if Date().timeIntervalSince(silenceStart) >= silenceTimeoutSeconds {
                            didTriggerSilenceStop = true
                            shouldAutoStop = true
                        }
                    } else {
                        silenceStartedAt = Date()
                    }
                }
            }
        }
        lock.unlock()

        onPCMChunk?(chunk, 16_000)
        if shouldEmitLevel {
            onLevel(normalizedLevel)
        }
        if shouldAutoStop {
            onSilenceAutoStop()
        }
    }

    // MARK: - 16-bit PCM WAV Writer

    public static func writeWAV(samples: [Float], sampleRate: Int, to url: URL) throws {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * 2)
        let riffSize = UInt32(36) + dataSize

        var data = Data(capacity: Int(44 + dataSize))
        data.append(contentsOf: "RIFF".utf8)
        data.append(contentsOf: withUnsafeBytes(of: riffSize.littleEndian) { Array($0) })
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        let fmtSize: UInt32 = 16
        data.append(contentsOf: withUnsafeBytes(of: fmtSize.littleEndian) { Array($0) })
        let audioFormat: UInt16 = 1 // PCM
        data.append(contentsOf: withUnsafeBytes(of: audioFormat.littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: numChannels.littleEndian) { Array($0) })
        let sr = UInt32(sampleRate)
        data.append(contentsOf: withUnsafeBytes(of: sr.littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })
        data.append(contentsOf: "data".utf8)
        data.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })

        for s in samples {
            let clamped = min(max(s, -1.0), 1.0)
            var int16 = Int16(clamped * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        try data.write(to: url, options: .atomic)
    }
}
