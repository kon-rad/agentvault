import Foundation

/// Full recognized input, independent of the compact presentation or the eventual route.
public struct VoiceTurnInput: Equatable, Sendable {
    public let transcript: String
    public let context: VoiceContextSnapshot

    public init(transcript: String, context: VoiceContextSnapshot) {
        self.transcript = transcript
        self.context = context
    }
}

/// Processors may produce a command plan today, or a sourced answer in a future RAG route.
/// Audio capture and pause detection do not depend on either output schema.
public protocol VoiceTurnProcessing: Sendable {
    associatedtype Output: Sendable
    func process(_ input: VoiceTurnInput) async throws -> Output
}

public struct VoiceCommandTurnProcessor: VoiceTurnProcessing {
    private let config: VoiceConfig

    public init(config: VoiceConfig) { self.config = config }

    public func process(_ input: VoiceTurnInput) async throws -> VoiceLLMTranslationResult {
        try await VoiceLLMClient(config: config).translate(transcript: input.transcript, context: input.context)
    }
}
