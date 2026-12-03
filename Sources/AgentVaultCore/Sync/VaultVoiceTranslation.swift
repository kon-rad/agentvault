import Foundation

/// Paired clients send context, never model credentials, to the authenticated companion.
public struct VaultVoiceTranslationRequest: Codable, Sendable {
    public var transcript: String
    public var context: VoiceContextSnapshot
    public init(transcript: String, context: VoiceContextSnapshot) {
        self.transcript = transcript
        self.context = context
    }
}
