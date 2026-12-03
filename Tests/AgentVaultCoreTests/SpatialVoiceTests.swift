import Foundation
import Testing
@testable import AgentVaultCore

@Suite("VisionOS Spatial Voice Commands (P6)")
struct SpatialVoiceTests {
    @Test("VoiceFastPath matches spatial enter/exit, scene switch, and transform phrases")
    func fastPathSpatialPhrases() {
        let enter = VoiceFastPath.match(transcript: "Enter immersive space", activeTab: "timeline")
        #expect(enter?.commands == [.spatialMode(action: "enter")])

        let exit = VoiceFastPath.match(transcript: "exit immersive", activeTab: "timeline")
        #expect(exit?.commands == [.spatialMode(action: "exit")])

        let emb = VoiceFastPath.match(transcript: "switch to embedding space", activeTab: "timeline")
        #expect(emb?.commands == [.spatialScene(scene: "embedding-space")])

        let tl = VoiceFastPath.match(transcript: "switch to timeline", activeTab: "embedding-space")
        #expect(tl?.commands == [.spatialScene(scene: "timeline")])

        let closer = VoiceFastPath.match(transcript: "bring closer", activeTab: "timeline")
        #expect(closer?.commands == [.spatialTransform(action: "bring_closer")])

        let reset = VoiceFastPath.match(transcript: "reset room", activeTab: "timeline")
        #expect(reset?.commands == [.spatialTransform(action: "reset_room")])
    }

    @Test("VoiceCommandValidator decodes and validates spatial JSON operations")
    func validatorSpatialOps() throws {
        let json = """
        {
          "commands": [
            {"op": "spatial_mode", "action": "enter"},
            {"op": "spatial_scene", "scene": "embedding space"},
            {"op": "spatial_transform", "action": "scale_up"}
          ],
          "summary": "Entered 3D Embedding Space and scaled up",
          "confidence": 0.96
        }
        """
        let ctx = VoiceContextSnapshot(activeTab: "overview")
        let validated = try VoiceCommandValidator.decodeAndValidate(rawJSON: json, context: ctx)
        #expect(validated.commands == [
            .spatialMode(action: "enter"),
            .spatialScene(scene: "embedding-space"),
            .spatialTransform(action: "scale_up")
        ])
    }
}
