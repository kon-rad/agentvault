import Foundation

/// Runtime-compiled Metal Shading Language source for the 3D AgentVault timeline.
/// Using `MTLDevice.makeLibrary(source:)` keeps `AgentVaultTimeline` 100% pure SwiftPM with zero `.xcodeproj` dependency.
enum TimelineShaderSource {
    static let msl: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct FrameUniforms {
        float4x4 viewProj;
        float3 cameraPos;
        float playheadX;
        float ribbonHeight;
        float timeNow;
        float playheadActive;
        float flashDecay;
    };

    // ---------------------------------------------------------
    // 1. Line / Spine / Grid / Subagent Tether Pipeline
    // ---------------------------------------------------------
    struct LineVertex {
        float3 position;
        float4 color;
    };

    struct LineOut {
        float4 position [[position]];
        float4 color;
    };

    vertex LineOut line_vertex(
        const device LineVertex* verts [[buffer(0)]],
        constant FrameUniforms& u [[buffer(1)]],
        uint vid [[vertex_id]]
    ) {
        LineOut out;
        out.position = u.viewProj * float4(verts[vid].position, 1.0);
        out.color = verts[vid].color;
        return out;
    }

    fragment float4 line_fragment(LineOut in [[stage_in]]) {
        return in.color;
    }

    // ---------------------------------------------------------
    // 2. Session Ribbon Wall Pipeline (with Harness Border + Optional Transcript Texture)
    // ---------------------------------------------------------
    struct RibbonUniform {
        float xStart;
        float xEnd;
        float zPos;
        float height;
        float4 harnessColor;
        float hasTexture;
        float isSelected;
        float isHovered;
        float pad;
    };

    struct RibbonOut {
        float4 position [[position]];
        float2 uv;
        float3 worldPos;
        float4 harnessColor;
        float ribbonWidth;
        float ribbonHeight;
        float hasTexture;
        float isSelected;
        float isHovered;
    };

    vertex RibbonOut ribbon_vertex(
        uint vid [[vertex_id]],
        constant FrameUniforms& u [[buffer(0)]],
        constant RibbonUniform& r [[buffer(1)]]
    ) {
        // 6 vertices forming a quad in XY at z = r.zPos
        const float2 corners[6] = {
            float2(0.0, 0.0), float2(1.0, 0.0), float2(1.0, 1.0),
            float2(0.0, 0.0), float2(1.0, 1.0), float2(0.0, 1.0)
        };
        float2 c = corners[vid];
        float x = mix(r.xStart, r.xEnd, c.x);
        float y = c.y * r.height;
        float3 wp = float3(x, y, r.zPos);

        RibbonOut out;
        out.position = u.viewProj * float4(wp, 1.0);
        // Flip V so text renders top-to-bottom on Y
        out.uv = float2(c.x, 1.0 - c.y);
        out.worldPos = wp;
        out.harnessColor = r.harnessColor;
        out.ribbonWidth = max(0.05, r.xEnd - r.xStart);
        out.ribbonHeight = r.height;
        out.hasTexture = r.hasTexture;
        out.isSelected = r.isSelected;
        out.isHovered = r.isHovered;
        return out;
    }

    fragment float4 ribbon_fragment(
        RibbonOut in [[stage_in]],
        constant FrameUniforms& u [[buffer(0)]],
        texture2d<float> transcriptTex [[texture(0)]],
        sampler texSampler [[sampler(0)]]
    ) {
        // Compute world-space distance to ribbon edges for crisp harness-colored border rails
        float distLeft = in.uv.x * in.ribbonWidth;
        float distRight = (1.0 - in.uv.x) * in.ribbonWidth;
        float distTop = in.uv.y * in.ribbonHeight;
        float distBottom = (1.0 - in.uv.y) * in.ribbonHeight;

        float railY = 0.11;
        float railX = min(0.09, in.ribbonWidth * 0.22);

        float isEdgeY = 1.0 - smoothstep(railY * 0.7, railY, min(distTop, distBottom));
        float isEdgeX = 1.0 - smoothstep(railX * 0.7, railX, min(distLeft, distRight));
        float borderMask = max(isEdgeY, isEdgeX);

        // Clean dark translucent glass interior (no text or horizontal lines — only vertical event bars)
        float3 col = float3(0.055, 0.065, 0.090);
        float bgAlpha = 0.62;

        // Playhead sweep highlight along the ribbon body
        float dxPlay = u.playheadX - in.worldPos.x;
        float sweepGlow = exp(-abs(dxPlay) * 2.8) * 0.22;
        col += in.harnessColor.rgb * sweepGlow;

        // Selection / hover lift
        if (in.isHovered > 0.5) {
            col += in.harnessColor.rgb * 0.14;
        }
        if (in.isSelected > 0.5) {
            col += in.harnessColor.rgb * 0.22;
        }

        // Apply vivid harness-colored border frame
        float3 borderColor = in.harnessColor.rgb * (in.isSelected > 0.5 ? 1.35 : 1.05);
        col = mix(col, borderColor, borderMask);
        float alpha = mix(bgAlpha, 0.98, borderMask);

        return float4(col, alpha);
    }

    // ---------------------------------------------------------
    // 3. Instanced Event Flash Stripes Pipeline (Zero-Compute GPU Playback!)
    // ---------------------------------------------------------
    struct EventInstance {
        float xPos;
        float zPos;
        float halfWidth;
        float heightFrac;
        float4 color;
        float yOffset;
        float sideSign;
        float pad0;
        float pad1;
    };

    struct EventOut {
        float4 position [[position]];
        float2 uv;
        float4 color;
        float flash;
    };

    vertex EventOut event_vertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        const device EventInstance* instances [[buffer(0)]],
        constant FrameUniforms& u [[buffer(1)]]
    ) {
        const float2 corners[6] = {
            float2(-1.0, 0.0), float2(1.0, 0.0), float2(1.0, 1.0),
            float2(-1.0, 0.0), float2(1.0, 1.0), float2(-1.0, 1.0)
        };
        EventInstance inst = instances[iid];
        float2 c = corners[vid];

        // Compute zero-compute playhead flash boost right on the GPU
        float delta = u.playheadX - inst.xPos;
        float flash = 0.0;
        if (delta >= 0.0) {
            flash = exp(-u.flashDecay * delta);
        } else {
            // Tiny anticipation glow just ahead of playhead
            flash = exp(delta * 8.0) * 0.25;
        }

        // Expand slightly in width & height during a flash pulse
        float hw = inst.halfWidth * (1.0 + flash * 1.45);
        float h = (u.ribbonHeight - 0.24) * clamp(inst.heightFrac, 0.18, 1.0);
        float x = inst.xPos + c.x * hw;
        float y = 0.12 + inst.yOffset + c.y * h;
        float z = inst.zPos + inst.sideSign * 0.022;

        EventOut out;
        out.position = u.viewProj * float4(x, y, z, 1.0);
        out.uv = float2(c.x * 0.5 + 0.5, c.y);
        out.color = inst.color;
        out.flash = flash;
        return out;
    }

    fragment float4 event_fragment(EventOut in [[stage_in]]) {
        // Soft horizontal glow falloff across the stripe
        float edge = 1.0 - abs(in.uv.x * 2.0 - 1.0);
        float core = smoothstep(0.0, 0.45, edge);
        float3 baseCol = in.color.rgb * (0.72 + in.flash * 0.95);
        // Add hot white-tinted core on active flash
        float3 hotCol = mix(baseCol, float3(1.0, 1.0, 1.0), in.flash * 0.42 * core);
        float alpha = clamp((0.55 + in.flash * 0.45) * core, 0.0, 0.98);
        return float4(hotCol, alpha);
    }

    // ---------------------------------------------------------
    // 4. Translucent Playhead Plane Pipeline
    // ---------------------------------------------------------
    struct PlaneVertex {
        float3 position;
        float2 uv;
    };

    struct PlaneOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex PlaneOut plane_vertex(
        const device PlaneVertex* verts [[buffer(0)]],
        constant FrameUniforms& u [[buffer(1)]],
        uint vid [[vertex_id]]
    ) {
        PlaneOut out;
        out.position = u.viewProj * float4(verts[vid].position, 1.0);
        out.uv = verts[vid].uv;
        return out;
    }

    fragment float4 plane_fragment(PlaneOut in [[stage_in]]) {
        float edgeGlow = 1.0 - smoothstep(0.0, 0.06, min(in.uv.y, 1.0 - in.uv.y));
        float3 col = mix(float3(0.45, 0.85, 1.0), float3(1.0, 1.0, 1.0), edgeGlow);
        float alpha = mix(0.11, 0.65, edgeGlow);
        return float4(col, alpha);
    }
    """
}
