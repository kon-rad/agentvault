#if os(macOS)
import Foundation
@preconcurrency import AVFoundation
import Vision
import CoreVideo

/// Real-time on-device webcam hand tracker powered by `AVFoundation` + Apple `Vision`
/// (`VNDetectHumanHandPoseRequest` on the Apple Silicon Neural Engine).
///
/// - Captures at `960×540` (or `1280×720`) with `alwaysDiscardsLateVideoFrames = true`.
/// - Runs Vision inference on a dedicated serial queue so `@MainActor` and Metal stay at 120 FPS.
/// - Emits `HandGestureFrame` updates to `@MainActor` subscribers.
@MainActor
public final class VisionHandTracker: ObservableObject {
    @Published public private(set) var availability: HandCameraAvailability = .off
    @Published public private(set) var latestFrame: HandGestureFrame = .empty
    @Published public private(set) var availableCameras: [CameraOption] = []
    @Published public private(set) var selectedCameraID: String?
    @Published public private(set) var trackingFPS: Double = 0

    /// Live `AVCaptureSession` exposed for `AVCaptureVideoPreviewLayer` inside `HandPreviewPIPView`.
    public let captureSession = AVCaptureSession()

    /// Optional callback fired on `@MainActor` for every processed hand frame.
    public var onFrame: ((HandGestureFrame) -> Void)?

    public struct CameraOption: Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String
    }

    private let processingQueue = DispatchQueue(label: "com.argo.agentvault.handtracking", qos: .userInteractive)
    private var captureGeneration = 0
    private let frameDelegate: CaptureFrameDelegate
    private var fpsFrameCount: Int = 0
    private var fpsWindowStart: Double = 0

    public init(config: HandTrackingConfig = HandTrackingConfig()) {
        self.frameDelegate = CaptureFrameDelegate(config: config)
        self.frameDelegate.onGestureFrame = { [weak self] frame in
            Task { @MainActor [weak self] in
                self?.handleProcessedFrame(frame)
            }
        }
        refreshCameraList()
    }

    deinit {
        let session = captureSession
        processingQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    public func refreshCameraList() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        availableCameras = discovery.devices.map { CameraOption(id: $0.uniqueID, name: $0.localizedName) }
        if selectedCameraID == nil || !availableCameras.contains(where: { $0.id == selectedCameraID }) {
            selectedCameraID = AVCaptureDevice.default(for: .video)?.uniqueID ?? availableCameras.first?.id
        }
    }

    public func start() {
        guard availability != .running, availability != .requestingPermission else { return }

        captureGeneration += 1
        let generation = captureGeneration
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStartSession()
        case .notDetermined:
            availability = .requestingPermission
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    if granted {
                        self.configureAndStartSession()
                    } else {
                        self.availability = .permissionDenied
                    }
                }
            }
        case .denied, .restricted:
            availability = .permissionDenied
        @unknown default:
            availability = .unavailable("Unknown camera authorization state.")
        }
    }

    public func stop() {
        captureGeneration += 1
        let session = captureSession
        let delegate = frameDelegate
        availability = .off
        latestFrame = .empty
        trackingFPS = 0
        fpsFrameCount = 0
        fpsWindowStart = 0

        processingQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
            session.beginConfiguration()
            for input in session.inputs { session.removeInput(input) }
            for output in session.outputs { session.removeOutput(output) }
            session.commitConfiguration()
            delegate.resetRecognizer()
        }
    }

    public func selectCamera(id: String) {
        guard id != selectedCameraID else { return }
        selectedCameraID = id
        if availability == .running {
            configureAndStartSession()
        }
    }

    private func configureAndStartSession() {
        refreshCameraList()
        guard let targetID = selectedCameraID else {
            availability = .unavailable("No webcam detected on this Mac.")
            return
        }

        let session = captureSession
        let delegate = frameDelegate
        captureGeneration += 1
        let generation = captureGeneration
        let queue = processingQueue

        queue.async { [weak self] in
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                mediaType: .video,
                position: .unspecified
            )
            guard let device = discovery.devices.first(where: { $0.uniqueID == targetID })
                    ?? AVCaptureDevice.default(for: .video) else {
                Task { @MainActor [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    self.availability = .unavailable("Selected camera is unavailable.")
                }
                return
            }

            session.beginConfiguration()
            if session.canSetSessionPreset(.iFrame960x540) {
                session.sessionPreset = .iFrame960x540
            } else if session.canSetSessionPreset(.hd1280x720) {
                session.sessionPreset = .hd1280x720
            } else {
                session.sessionPreset = .medium
            }

            for existing in session.inputs {
                session.removeInput(existing)
            }
            for existing in session.outputs {
                session.removeOutput(existing)
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else {
                    session.commitConfiguration()
                    Task { @MainActor [weak self] in
                        guard let self, self.captureGeneration == generation else { return }
                        self.availability = .unavailable("Could not attach camera input.")
                    }
                    return
                }
                session.addInput(input)

                let output = AVCaptureVideoDataOutput()
                output.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(delegate, queue: queue)

                guard session.canAddOutput(output) else {
                    session.commitConfiguration()
                    Task { @MainActor [weak self] in
                        guard let self, self.captureGeneration == generation else { return }
                        self.availability = .unavailable("Could not attach video data output.")
                    }
                    return
                }
                session.addOutput(output)
                if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false // The Vision-to-canvas mapping mirrors X.
                }
                session.commitConfiguration()

                delegate.resetRecognizer()
                if !session.isRunning {
                    session.startRunning()
                }

                Task { @MainActor [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    self.availability = .running
                }
            } catch {
                session.commitConfiguration()
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    self.availability = .unavailable(msg)
                }
            }
        }
    }

    private func handleProcessedFrame(_ frame: HandGestureFrame) {
        guard availability == .running else { return }
        latestFrame = frame

        fpsFrameCount += 1
        if fpsWindowStart == 0 {
            fpsWindowStart = frame.timestamp
        } else if frame.timestamp - fpsWindowStart >= 1.0 {
            trackingFPS = Double(fpsFrameCount) / max(frame.timestamp - fpsWindowStart, 0.001)
            fpsFrameCount = 0
            fpsWindowStart = frame.timestamp
        }

        onFrame?(frame)
    }
}

// MARK: - Background Vision Sample Buffer Delegate

private final class CaptureFrameDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let sequenceHandler = VNSequenceRequestHandler()
    private let handPoseRequest: VNDetectHumanHandPoseRequest
    private let recognizer: PinchGestureRecognizer
    private let minConfidence: Float
    var onGestureFrame: ((HandGestureFrame) -> Void)?

    init(config: HandTrackingConfig) {
        let req = VNDetectHumanHandPoseRequest()
        req.maximumHandCount = 2
        self.handPoseRequest = req
        self.recognizer = PinchGestureRecognizer(config: config)
        self.minConfidence = config.minLandmarkConfidence
        super.init()
    }

    func resetRecognizer() {
        recognizer.reset()
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard timestamp.isFinite else { return }

        do {
            try sequenceHandler.perform([handPoseRequest], on: pixelBuffer, orientation: .up)
            let observations = handPoseRequest.results ?? []
            var rawHands: [RawTrackedHand] = []
            rawHands.reserveCapacity(observations.count)

            for obs in observations {
                let chirality: HandChirality
                switch obs.chirality {
                case .left: chirality = .left
                case .right: chirality = .right
                default: chirality = .unknown
                }

                let recognized = try obs.recognizedPoints(.all)
                var joints: [HandJointKey: HandJointPoint] = [:]
                joints.reserveCapacity(recognized.count)

                for (vnKey, pt) in recognized {
                    guard pt.confidence >= minConfidence,
                          let key = Self.mapJoint(vnKey) else {
                        continue
                    }
                    // Vision origin is bottom-left. Flip Y to top-left and mirror X so
                    // moving your physical right hand right moves right on screen.
                    joints[key] = HandJointPoint(
                        x: 1.0 - Double(pt.location.x),
                        y: 1.0 - Double(pt.location.y),
                        confidence: pt.confidence
                    )
                }

                if joints[.thumbTip] != nil && joints[.indexTip] != nil {
                    rawHands.append(RawTrackedHand(chirality: chirality, joints: joints))
                }
            }

            let frame = recognizer.process(rawHands: rawHands, timestamp: timestamp)
            onGestureFrame?(frame)
        } catch {
            // Transient Vision frame errors are non-fatal; drop this frame silently.
        }
    }

    private static func mapJoint(_ key: VNHumanHandPoseObservation.JointName) -> HandJointKey? {
        switch key {
        case .wrist: return .wrist
        case .thumbCMC: return .thumbCMC
        case .thumbMP: return .thumbMP
        case .thumbIP: return .thumbIP
        case .thumbTip: return .thumbTip
        case .indexMCP: return .indexMCP
        case .indexPIP: return .indexPIP
        case .indexDIP: return .indexDIP
        case .indexTip: return .indexTip
        case .middleMCP: return .middleMCP
        case .middlePIP: return .middlePIP
        case .middleDIP: return .middleDIP
        case .middleTip: return .middleTip
        case .ringMCP: return .ringMCP
        case .ringPIP: return .ringPIP
        case .ringDIP: return .ringDIP
        case .ringTip: return .ringTip
        case .littleMCP: return .littleMCP
        case .littlePIP: return .littlePIP
        case .littleDIP: return .littleDIP
        case .littleTip: return .littleTip
        default: return nil
        }
    }
}
#endif
