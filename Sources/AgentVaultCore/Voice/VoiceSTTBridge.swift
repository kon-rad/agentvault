import ArgoSpeech
import Foundation
import Speech

public enum AppleSTTAssetStatus: String, Equatable, Sendable {
    case installed
    case downloadable
    case unsupported
    case requiresMacOS26Fallback

    public var label: String {
        switch self {
        case .installed: return "Installed"
        case .downloadable: return "Download Required"
        case .unsupported: return "Unsupported Locale"
        case .requiresMacOS26Fallback: return "macOS 15 On-Device Fallback"
        }
    }
}

public enum VoiceSTTError: Error, LocalizedError, Sendable {
    case emptyTranscript
    case remoteMissingApiKey
    case remoteHTTPError(Int, String)
    case parakeetNativeBindingUnavailable(String?)
    case speechRecognizerUnavailable

    public var errorDescription: String? {
        switch self {
        case .emptyTranscript:
            return "Could not hear any recognizable speech."
        case .remoteMissingApiKey:
            return "Remote Whisper STT requires an API key in Settings."
        case .remoteHTTPError(let code, let body):
            return "Remote STT HTTP \(code): \(body.prefix(200))"
        case .parakeetNativeBindingUnavailable(let path):
            let extra = path.map { " Selected model: \($0)." } ?? ""
            return "Parakeet GGUF inference requires building ArgoSpeech with ARGOSPEECH_TRANSCRIBE_CPP_PACKAGE.\(extra) Switch to Apple On-Device for immediate local STT."
        case .speechRecognizerUnavailable:
            return "On-device speech recognition is unavailable for this locale."
        }
    }
}

public struct VoiceTranscriptionResult: Equatable, Sendable {
    public var rawText: String
    public var correctedText: String
    public var engineId: String
    public var modelName: String?
    public var latencyMs: Int

    public init(rawText: String, correctedText: String, engineId: String, modelName: String?, latencyMs: Int) {
        self.rawText = rawText
        self.correctedText = correctedText
        self.engineId = engineId
        self.modelName = modelName
        self.latencyMs = latencyMs
    }
}

/// Optional OpenAI-compatible remote STT adapter (`/v1/audio/transcriptions`) conforming to `ArgoSpeech.SpeechRecognitionEngine`.
public actor OpenAICompatibleSTTEngine: SpeechRecognitionEngine {
    public nonisolated let id = "openai-compatible-whisper"
    public nonisolated let capabilities = SpeechEngineCapabilities(
        batch: true, streaming: false, contextualBiasing: false, wordTimings: false
    )

    private let endpoint: URL
    private let model: String
    private let apiKey: String?
    private let locale: String

    public init(endpoint: URL, model: String, apiKey: String?, locale: String = "en-US") {
        self.endpoint = endpoint
        self.model = model
        self.apiKey = apiKey
        self.locale = locale
    }

    public func prepare() async throws {}

    public func transcribe(file: URL, context: SpeechContextProfile?) async throws -> SpeechResult {
        guard let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw VoiceSTTError.remoteMissingApiKey
        }
        let audioData = try Data(contentsOf: file)
        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func appendField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        appendField(name: "model", value: model)
        let lang = locale.split(separator: "-").first.map(String.init) ?? "en"
        appendField(name: "language", value: lang)

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        req.httpBody = body

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw VoiceSTTError.remoteHTTPError(0, "No HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw VoiceSTTError.remoteHTTPError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        let rawText: String
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = obj["text"] as? String {
            rawText = text
        } else {
            rawText = String(data: data, encoding: .utf8) ?? ""
        }
        let corrected = SpeechCorrector.correct(rawText, using: context, locale: locale)
        return SpeechResult(
            rawText: rawText,
            correctedText: corrected.correctedText,
            language: locale,
            engineID: id,
            modelRevision: model,
            corrections: corrected.corrections
        )
    }

    public func startStream(context: SpeechContextProfile?) async throws -> any SpeechStream {
        throw VoiceSTTError.speechRecognizerUnavailable
    }
}

/// Bridges `AgentVault` to `ArgoSpeech`, manages domain vocabulary (`SpeechContextProfile`),
/// macOS 15 `SFSpeechRecognizer` fallback, and `SpeechModelStore` for local GGUF models.
public enum VoiceSTTBridge {
    public static func defaultSpeechModelDirectory() -> URL {
        VaultDatabase.defaultDirectoryURL()
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("speech", isDirectory: true)
    }

    public static func makeModelStore() -> SpeechModelStore {
        SpeechModelStore(directory: defaultSpeechModelDirectory())
    }

    /// Built-in AgentVault domain vocabulary profile with harness aliases + live projects/machines.
    public static func buildContextProfile(
        locale: String = "en-US",
        projects: [String] = [],
        machines: [String] = [],
        machineAliases: [String: String] = [:]
    ) -> SpeechContextProfile {
        var terms: [SpeechTerm] = [
            SpeechTerm(
                id: "harness-claude-code",
                canonical: "claude-code",
                aliases: ["clawed", "claude code", "cloud code", "clod", "claude harness", "clawed harness"],
                locale: locale
            ),
            SpeechTerm(
                id: "harness-codex",
                canonical: "codex",
                aliases: ["code x", "codex harness", "code ex"],
                locale: locale
            ),
            SpeechTerm(
                id: "harness-hermes",
                canonical: "hermes",
                aliases: ["herms", "hermes agent", "hermes harness"],
                locale: locale
            ),
            SpeechTerm(
                id: "harness-pi-agent",
                canonical: "pi-agent",
                aliases: ["pie agent", "pi harness", "pi agent"],
                locale: locale
            ),
            SpeechTerm(
                id: "harness-agy",
                canonical: "agy",
                aliases: ["antigravity", "anti gravity", "a g y"],
                locale: locale
            ),
            SpeechTerm(
                id: "app-agentvault",
                canonical: "AgentVault",
                aliases: ["agent vault"],
                locale: locale
            )
        ]

        var seenIds = Set(terms.map(\.id))
        for proj in projects.prefix(24) {
            let base = URL(fileURLWithPath: proj).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { continue }
            let id = "project-\(base.lowercased())"
            guard seenIds.insert(id).inserted else { continue }
            terms.append(SpeechTerm(id: id, canonical: base, aliases: [], locale: locale, boost: 0.8))
        }

        for mach in machines.prefix(12) {
            let alias = machineAliases[mach]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let canonical = (alias?.isEmpty == false) ? alias! : mach
            let id = "machine-\(mach.lowercased())"
            guard seenIds.insert(id).inserted else { continue }
            terms.append(SpeechTerm(id: id, canonical: canonical, aliases: alias != nil ? [mach] : [], locale: locale, boost: 0.8))
        }

        return SpeechContextProfile(locales: [locale], terms: terms)
    }

    // MARK: - Apple On-Device Asset Status (macOS 26+)

    public static func checkAppleDictationStatus(locale: String) async -> AppleSTTAssetStatus {
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            let loc = Locale(identifier: locale)
            guard await DictationTranscriber.supportedLocale(equivalentTo: loc) != nil else {
                return .unsupported
            }
            let module = DictationTranscriber(locale: loc, preset: .longDictation)
            let status = await AssetInventory.status(forModules: [module])
            switch status {
            case .installed: return .installed
            case .unsupported: return .unsupported
            default: return .downloadable
            }
        } else {
            return .requiresMacOS26Fallback
        }
    }

    public static func downloadAppleDictationAssets(locale: String) async throws -> AppleSTTAssetStatus {
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            let engine = AppleDictationEngine(locale: Locale(identifier: locale))
            try await engine.prepare()
            return await checkAppleDictationStatus(locale: locale)
        } else {
            return .requiresMacOS26Fallback
        }
    }

    // MARK: - Managed & Local GGUF Discovery

    public static func discoverLocalGGUFModels(customPath: String? = nil) -> [URL] {
        var found: [URL] = []
        let dir = defaultSpeechModelDirectory()
        if let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            found.append(contentsOf: items.filter { $0.pathExtension.lowercased() == "gguf" })
        }
        if let customPath, !customPath.isEmpty {
            let u = URL(fileURLWithPath: customPath)
            if FileManager.default.fileExists(atPath: u.path) && !found.contains(u) {
                found.insert(u, at: 0)
            }
        }
        return found.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    public static func parakeetInstalledURL() async -> URL? {
        let store = makeModelStore()
        return try? await store.installedModel(.parakeetUnifiedQ4)
    }

    public static func installParakeetModel() async throws -> URL {
        let store = makeModelStore()
        return try await store.install(.parakeetUnifiedQ4)
    }

    // MARK: - Live Streaming (Apple On-Device macOS 26+)

    public static func startLiveStreamIfSupported(
        config: VoiceConfig,
        profile: SpeechContextProfile
    ) async -> (any SpeechStream)? {
        guard config.sttEngine == .appleOnDevice else { return nil }
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            do {
                let engine = AppleDictationEngine(locale: Locale(identifier: config.sttLocale))
                let service = try ArgoSpeechService(engines: [engine], profile: profile)
                try await service.prepare(engine: engine.id)
                return try await service.startStream(context: profile)
            } catch {
                return nil
            }
        }
        return nil
    }

    // MARK: - Batch Transcription

    public static func transcribe(
        wavURL: URL,
        config: VoiceConfig,
        profile: SpeechContextProfile
    ) async throws -> VoiceTranscriptionResult {
        let start = Date()

        switch config.sttEngine {
        case .appleOnDevice:
            if #available(macOS 26, iOS 26, visionOS 26, *) {
                let engine = AppleDictationEngine(locale: Locale(identifier: config.sttLocale))
                let service = try ArgoSpeechService(engines: [engine], profile: profile)
                try await service.prepare(engine: engine.id)
                let res = try await service.transcribe(file: wavURL, context: profile)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                let cleaned = res.correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { throw VoiceSTTError.emptyTranscript }
                return VoiceTranscriptionResult(
                    rawText: res.rawText,
                    correctedText: cleaned,
                    engineId: res.engineID,
                    modelName: "Apple SpeechAnalyzer (\(config.sttLocale))",
                    latencyMs: ms
                )
            } else {
                let raw = try await transcribeWithSFSpeechRecognizer(wavURL: wavURL, locale: config.sttLocale)
                let corrected = SpeechCorrector.correct(raw, using: profile, locale: config.sttLocale)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                let cleaned = corrected.correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { throw VoiceSTTError.emptyTranscript }
                return VoiceTranscriptionResult(
                    rawText: raw,
                    correctedText: cleaned,
                    engineId: "apple-sf-speech-fallback",
                    modelName: "SFSpeechRecognizer (\(config.sttLocale))",
                    latencyMs: ms
                )
            }

        case .parakeetLocal:
            #if ARGOSPEECH_HAS_TRANSCRIBE_CPP
            let store = makeModelStore()
            let engine = TranscribeCppEngine(store: store)
            let service = try ArgoSpeechService(engines: [engine], profile: profile)
            try await service.prepare(engine: engine.id)
            let res = try await service.transcribe(file: wavURL, context: profile)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let cleaned = res.correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { throw VoiceSTTError.emptyTranscript }
            return VoiceTranscriptionResult(
                rawText: res.rawText,
                correctedText: cleaned,
                engineId: res.engineID,
                modelName: config.sttModelPath ?? SpeechModelManifest.parakeetUnifiedQ4.id,
                latencyMs: ms
            )
            #else
            throw VoiceSTTError.parakeetNativeBindingUnavailable(config.sttModelPath)
            #endif

        case .remoteWhisper:
            let engine = OpenAICompatibleSTTEngine(
                endpoint: config.sttRemoteEndpoint,
                model: config.sttRemoteModel,
                apiKey: config.sttRemoteApiKey,
                locale: config.sttLocale
            )
            let service = try ArgoSpeechService(engines: [engine], profile: profile)
            try await service.prepare(engine: engine.id)
            let res = try await service.transcribe(file: wavURL, context: profile)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let cleaned = res.correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { throw VoiceSTTError.emptyTranscript }
            return VoiceTranscriptionResult(
                rawText: res.rawText,
                correctedText: cleaned,
                engineId: res.engineID,
                modelName: config.sttRemoteModel,
                latencyMs: ms
            )
        }
    }

    // MARK: - macOS 15 On-Device Fallback

    private static func transcribeWithSFSpeechRecognizer(wavURL: URL, locale: String) async throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)), recognizer.isAvailable else {
            throw VoiceSTTError.speechRecognizerUnavailable
        }
        let req = SFSpeechURLRecognitionRequest(url: wavURL)
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        req.shouldReportPartialResults = false

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            recognizer.recognitionTask(with: req) { result, error in
                guard !resumed else { return }
                if let error {
                    resumed = true
                    continuation.resume(throwing: error)
                } else if let result, result.isFinal {
                    resumed = true
                    continuation.resume(returning: result.bestTranscription.formattedString)
                }
            }
        }
    }
}
