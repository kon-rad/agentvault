#if os(macOS)
import SwiftUI
@preconcurrency import AVFoundation
import AppKit

/// Compact bottom-right rectangular webcam preview with real-time hand skeleton,
/// thumb/index pinch feedback rings, two-hand zoom tether, and status pill.
public struct HandPreviewPIPView: View {
    @ObservedObject var tracker: VisionHandTracker
    let onClose: () -> Void

    public init(tracker: VisionHandTracker, onClose: @escaping () -> Void) {
        self.tracker = tracker
        self.onClose = onClose
    }

    private var frame: HandGestureFrame { tracker.latestFrame }

    private var borderColor: Color {
        if frame.action.isActiveManipulation || frame.reticlePinched {
            return .green
        }
        if !frame.hands.isEmpty {
            return .cyan.opacity(0.85)
        }
        return .white.opacity(0.22)
    }

    public var body: some View {
        VStack(spacing: 0) {
            switch tracker.availability {
            case .running:
                livePreviewCard
            case .requestingPermission:
                statusCard(
                    icon: "camera.viewfinder",
                    title: "Requesting Camera...",
                    detail: "Approve camera access to enable local hand tracking.",
                    showSettingsButton: false
                )
            case .permissionDenied:
                statusCard(
                    icon: "hand.raised.slash",
                    title: "Camera Access Needed",
                    detail: "Enable Camera for AgentVault in System Settings -> Privacy & Security.",
                    showSettingsButton: true
                )
            case .unavailable(let reason):
                statusCard(
                    icon: "exclamationmark.triangle",
                    title: "Camera Unavailable",
                    detail: reason,
                    showSettingsButton: false
                )
            case .off:
                EmptyView()
            }
        }
    }

    // MARK: - Live Mirrored Video + Skeleton Overlay

    private var livePreviewCard: some View {
        ZStack(alignment: .bottom) {
            MirroredCameraPreviewLayer(session: tracker.captureSession)
                .frame(width: 244, height: 148)
                .clipped()

            // Real-time skeleton, thumb/index pinch ring, and 2-hand zoom tether
            Canvas { context, size in
                drawHands(in: &context, size: size)
            }
            .frame(width: 244, height: 148)
            .allowsHitTesting(false)

            // Top-right mini controls (camera switcher + close)
            VStack {
                HStack(spacing: 4) {
                    if tracker.trackingFPS > 1 {
                        Text("\(Int(tracker.trackingFPS.rounded())) fps")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55), in: Capsule())
                    }
                    Spacer()
                    if tracker.availableCameras.count > 1 {
                        Menu {
                            ForEach(tracker.availableCameras) { cam in
                                Button {
                                    tracker.selectCamera(id: cam.id)
                                } label: {
                                    if cam.id == tracker.selectedCameraID {
                                        Label(cam.name, systemImage: "checkmark")
                                    } else {
                                        Text(cam.name)
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath.camera")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(4)
                                .background(Color.black.opacity(0.55), in: Circle())
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(5)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Turn off Hand Control")
                }
                .padding(6)
                Spacer()
            }
            .frame(width: 244, height: 148)

            // Bottom status bar showing active hand & gesture
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text(frame.action.statusLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                if let zoom = frame.twoHandZoomIndicator {
                    Text(String(format: "%.2fx", zoom))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.green)
                } else {
                    Text("R:Pan  L:Orbit")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.68))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.68))
        }
        .frame(width: 244, height: 148)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(borderColor, lineWidth: frame.reticlePinched ? 2.5 : 1.5)
        )
        .shadow(color: frame.reticlePinched ? .green.opacity(0.45) : .black.opacity(0.45), radius: 10, y: 4)
        .animation(.easeOut(duration: 0.12), value: frame.reticlePinched)
    }

    private var statusDotColor: Color {
        if frame.reticlePinched || frame.action.isActiveManipulation { return .green }
        if !frame.hands.isEmpty { return .cyan }
        return .gray
    }

    // MARK: - Canvas Overlay Drawing

    private func drawHands(in context: inout GraphicsContext, size: CGSize) {
        // Draw subtle workspace inset frame (10% margin)
        let insetRect = CGRect(
            x: size.width * 0.10,
            y: size.height * 0.10,
            width: size.width * 0.80,
            height: size.height * 0.80
        )
        context.stroke(
            Path(roundedRect: insetRect, cornerRadius: 6),
            with: .color(.white.opacity(0.12)),
            style: StrokeStyle(lineWidth: 0.75, dash: [3, 3])
        )

        // Draw two-hand zoom tether bar when both hands are pinching
        if let (p1, p2) = frame.twoHandPinchPair {
            let a = CGPoint(x: p1.x * size.width, y: p1.y * size.height)
            let b = CGPoint(x: p2.x * size.width, y: p2.y * size.height)
            var tether = Path()
            tether.move(to: a)
            tether.addLine(to: b)
            context.stroke(tether, with: .color(.green.opacity(0.85)), lineWidth: 2.5)
        }

        for hand in frame.hands {
            let skeletonColor: Color = hand.isPinching
                ? .green.opacity(0.85)
                : (hand.chirality == .left ? .orange.opacity(0.75) : .cyan.opacity(0.78))

            // 1. Skeleton bones
            for (fromKey, toKey) in HandJointKey.boneConnections {
                guard let a = hand.joints[fromKey], let b = hand.joints[toKey] else { continue }
                var path = Path()
                path.move(to: CGPoint(x: a.x * size.width, y: a.y * size.height))
                path.addLine(to: CGPoint(x: b.x * size.width, y: b.y * size.height))
                context.stroke(path, with: .color(skeletonColor), lineWidth: 1.4)
            }

            // 2. Joint dots
            for (key, pt) in hand.joints where key != .thumbTip && key != .indexTip {
                let c = CGPoint(x: pt.x * size.width, y: pt.y * size.height)
                let r: CGFloat = 2.0
                context.fill(
                    Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                    with: .color(.white.opacity(0.75))
                )
            }

            // 3. Thumb & Index tips + live pinch bridge
            if let thumb = hand.joints[.thumbTip], let index = hand.joints[.indexTip] {
                let tp = CGPoint(x: thumb.x * size.width, y: thumb.y * size.height)
                let ip = CGPoint(x: index.x * size.width, y: index.y * size.height)

                let pinchColor: Color = switch hand.pinchPhase {
                case .pinched: .green
                case .approaching: .yellow
                case .open: .cyan
                }

                var bridge = Path()
                bridge.move(to: tp)
                bridge.addLine(to: ip)
                context.stroke(
                    bridge,
                    with: .color(pinchColor.opacity(0.95)),
                    lineWidth: hand.isPinching ? 3.0 : 1.8
                )

                for tip in [tp, ip] {
                    let r: CGFloat = hand.isPinching ? 4.5 : 3.8
                    let rect = CGRect(x: tip.x - r, y: tip.y - r, width: r * 2, height: r * 2)
                    context.fill(Path(ellipseIn: rect), with: .color(pinchColor))
                    context.stroke(Path(ellipseIn: rect), with: .color(.white), lineWidth: 1.0)
                }

                // Glowing pinch node at smoothed midpoint when pinched
                if hand.isPinching {
                    let mid = CGPoint(x: hand.pinchPoint.x * size.width, y: hand.pinchPoint.y * size.height)
                    let outerR: CGFloat = 10.0
                    let outerRect = CGRect(x: mid.x - outerR, y: mid.y - outerR, width: outerR * 2, height: outerR * 2)
                    context.stroke(Path(ellipseIn: outerRect), with: .color(.green.opacity(0.9)), lineWidth: 2.0)
                }
            }

            // 4. Handedness badge near wrist (R / L)
            if let wrist = hand.joints[.wrist] {
                let wp = CGPoint(x: wrist.x * size.width, y: min(wrist.y * size.height - 6, size.height - 26))
                let badge = Text(hand.chirality.shortLabel)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(hand.chirality == .left ? .orange : .cyan)
                context.draw(badge, at: wp)
            }
        }
    }

    // MARK: - Permission / Error Card

    private func statusCard(
        icon: String,
        title: String,
        detail: String,
        showSettingsButton: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.caption.weight(.semibold))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                }
                .buttonStyle(.plain)
            }
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if showSettingsButton {
                Button("Open Camera Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(width: 244)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
    }
}

// MARK: - Mirrored AVCaptureVideoPreviewLayer Bridge

private struct MirroredCameraPreviewLayer: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> CameraPreviewHostView {
        let view = CameraPreviewHostView()
        view.attach(session: session)
        return view
    }

    func updateNSView(_ nsView: CameraPreviewHostView, context: Context) {
        nsView.attach(session: session)
    }
}

@MainActor
private final class CameraPreviewHostView: NSView {
    private let previewLayer = AVCaptureVideoPreviewLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        previewLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(session: AVCaptureSession) {
        if previewLayer.session !== session {
            previewLayer.session = session
        }
        if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        CATransaction.commit()
    }
}
#endif
