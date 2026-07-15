import AppKit
import AVFoundation
import Vision
import ApplicationServices
import CoreGraphics
import CoreImage

private let minimumPointConfidence: VNConfidence = 0.24
private let mirrorCameraFeed = true
private let cameraFrameLimit: CFTimeInterval = 1.0 / 30.0
private let calibrationSampleCount = 14

private enum GameKey: String, CaseIterable, Hashable {
    case forward = "W"
    case left = "A"
    case back = "S"
    case right = "D"
    case guardBlock = "F"
    case dodge = "Space"

    var keyCode: CGKeyCode {
        switch self {
        case .forward:
            return 13
        case .left:
            return 0
        case .back:
            return 1
        case .right:
            return 2
        case .guardBlock:
            return 3
        case .dodge:
            return 49
        }
    }

    var sortOrder: Int {
        switch self {
        case .forward:
            return 0
        case .left:
            return 1
        case .back:
            return 2
        case .right:
            return 3
        case .guardBlock:
            return 4
        case .dodge:
            return 5
        }
    }
}

private enum MouseClick: String {
    case left = "Left Click"
    case right = "Right Click"
}

private enum ControlMode: String {
    case starting = "starting"
    case waiting = "waiting"
    case calibrating = "calibrating"
    case active = "active"
    case ducking = "ducking"
    case paused = "paused"
    case blocked = "blocked"
}

private enum BodySide: CaseIterable {
    case left
    case right

    var shoulder: VNHumanBodyPoseObservation.JointName {
        self == .left ? .leftShoulder : .rightShoulder
    }

    var elbow: VNHumanBodyPoseObservation.JointName {
        self == .left ? .leftElbow : .rightElbow
    }

    var wrist: VNHumanBodyPoseObservation.JointName {
        self == .left ? .leftWrist : .rightWrist
    }

    var click: MouseClick {
        self == .left ? .right : .left
    }

    var actionName: String {
        self == .left ? "left jab -> right click" : "right straight -> left click"
    }
}

private struct TimedPoint {
    let time: CFTimeInterval
    let point: CGPoint
}

private struct BodyPose {
    let points: [VNHumanBodyPoseObservation.JointName: CGPoint]

    func point(_ joint: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
        points[joint]
    }
}

private struct BodyMetrics {
    let torsoCenter: CGPoint
    let shoulderCenter: CGPoint
    let hipCenter: CGPoint
    let headPoint: CGPoint
    let shoulderWidth: CGFloat
    let torsoHeight: CGFloat
    let apparentScale: CGFloat

    static func average(_ metrics: [BodyMetrics]) -> BodyMetrics? {
        guard !metrics.isEmpty else {
            return nil
        }

        let count = CGFloat(metrics.count)
        let totalTorso = metrics.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.torsoCenter.x, y: $0.y + $1.torsoCenter.y) }
        let totalShoulder = metrics.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.shoulderCenter.x, y: $0.y + $1.shoulderCenter.y) }
        let totalHip = metrics.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.hipCenter.x, y: $0.y + $1.hipCenter.y) }
        let totalHead = metrics.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.headPoint.x, y: $0.y + $1.headPoint.y) }
        let totalShoulderWidth = metrics.reduce(CGFloat.zero) { $0 + $1.shoulderWidth }
        let totalTorsoHeight = metrics.reduce(CGFloat.zero) { $0 + $1.torsoHeight }
        let totalScale = metrics.reduce(CGFloat.zero) { $0 + $1.apparentScale }

        return BodyMetrics(
            torsoCenter: CGPoint(x: totalTorso.x / count, y: totalTorso.y / count),
            shoulderCenter: CGPoint(x: totalShoulder.x / count, y: totalShoulder.y / count),
            hipCenter: CGPoint(x: totalHip.x / count, y: totalHip.y / count),
            headPoint: CGPoint(x: totalHead.x / count, y: totalHead.y / count),
            shoulderWidth: totalShoulderWidth / count,
            torsoHeight: totalTorsoHeight / count,
            apparentScale: totalScale / count
        )
    }
}

private struct ControlIntent {
    let heldKeys: Set<GameKey>
    let tappedKeys: [GameKey]
    let mouseClicks: [MouseClick]
}

private struct ControlSnapshot {
    let mode: ControlMode
    let bodyCount: Int
    let heldKeys: Set<GameKey>
    let lastAction: String?
    let details: String
    let canSendInput: Bool
    let neutralMetrics: BodyMetrics?
    let currentMetrics: BodyMetrics?
    let ducking: Bool
}

private func poseDistance(_ first: CGPoint, _ second: CGPoint) -> CGFloat {
    hypot(first.x - second.x, first.y - second.y)
}

private func midpoint(_ first: CGPoint, _ second: CGPoint) -> CGPoint {
    CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
}

private func aspectFitRect(contentSize: CGSize, in bounds: CGRect) -> CGRect {
    guard contentSize.width > 0, contentSize.height > 0, bounds.width > 0, bounds.height > 0 else {
        return bounds
    }

    let scale = min(bounds.width / contentSize.width, bounds.height / contentSize.height)
    let width = contentSize.width * scale
    let height = contentSize.height * scale

    return CGRect(
        x: bounds.midX - width / 2,
        y: bounds.midY - height / 2,
        width: width,
        height: height
    )
}

private func displayPoint(_ point: CGPoint) -> CGPoint {
    mirrorCameraFeed ? CGPoint(x: 1 - point.x, y: point.y) : point
}

private func sortedKeyNames(_ keys: Set<GameKey>) -> String {
    let names = keys.sorted { $0.sortOrder < $1.sortOrder }.map(\.rawValue)
    return names.isEmpty ? "none" : names.joined(separator: " ")
}

private func angleDegrees(_ first: CGPoint, _ center: CGPoint, _ second: CGPoint) -> CGFloat {
    let firstVector = CGVector(dx: first.x - center.x, dy: first.y - center.y)
    let secondVector = CGVector(dx: second.x - center.x, dy: second.y - center.y)
    let dot = firstVector.dx * secondVector.dx + firstVector.dy * secondVector.dy
    let firstLength = max(hypot(firstVector.dx, firstVector.dy), 0.001)
    let secondLength = max(hypot(secondVector.dx, secondVector.dy), 0.001)
    let cosine = max(-1, min(1, dot / (firstLength * secondLength)))
    return acos(cosine) * 180 / .pi
}

private func metrics(for pose: BodyPose) -> BodyMetrics? {
    guard
        let leftShoulderRaw = pose.point(.leftShoulder),
        let rightShoulderRaw = pose.point(.rightShoulder),
        let leftHipRaw = pose.point(.leftHip),
        let rightHipRaw = pose.point(.rightHip)
    else {
        return nil
    }

    let leftShoulder = displayPoint(leftShoulderRaw)
    let rightShoulder = displayPoint(rightShoulderRaw)
    let leftHip = displayPoint(leftHipRaw)
    let rightHip = displayPoint(rightHipRaw)
    let shoulderCenter = midpoint(leftShoulder, rightShoulder)
    let hipCenter = midpoint(leftHip, rightHip)
    let torsoCenter = midpoint(shoulderCenter, hipCenter)

    let headPoint: CGPoint
    if let nose = pose.point(.nose) {
        headPoint = displayPoint(nose)
    } else if let neck = pose.point(.neck) {
        headPoint = displayPoint(neck)
    } else {
        headPoint = shoulderCenter
    }

    let shoulderWidth = poseDistance(leftShoulder, rightShoulder)
    let torsoHeight = poseDistance(shoulderCenter, hipCenter)
    let apparentScale = max(shoulderWidth * 0.72 + torsoHeight * 0.28, 0.001)

    return BodyMetrics(
        torsoCenter: torsoCenter,
        shoulderCenter: shoulderCenter,
        hipCenter: hipCenter,
        headPoint: headPoint,
        shoulderWidth: shoulderWidth,
        torsoHeight: torsoHeight,
        apparentScale: apparentScale
    )
}

private final class BoxingGestureController {
    private var neutralMetrics: BodyMetrics?
    private var calibrationSamples: [BodyMetrics] = []
    private var heldKeys: Set<GameKey> = []
    private var lastAction: String?
    private var lastActionUntil: CFTimeInterval = 0
    private var lastDuckState = false
    private var duckCooldownUntil: CFTimeInterval = 0
    private var punchReadyAt: CFTimeInterval = 0
    private var lastArmExtended: [BodySide: Bool] = [.left: false, .right: false]
    private var punchCooldownUntil: [BodySide: CFTimeInterval] = [.left: 0, .right: 0]
    private var wristTrails: [BodySide: [TimedPoint]] = [.left: [], .right: []]

    func resetCalibration() {
        neutralMetrics = nil
        calibrationSamples.removeAll()
        heldKeys.removeAll()
        lastDuckState = false
        lastArmExtended = [.left: false, .right: false]
        punchCooldownUntil = [.left: 0, .right: 0]
        wristTrails = [.left: [], .right: []]
    }

    func update(poses: [BodyPose], isPaused: Bool, now: CFTimeInterval = CACurrentMediaTime()) -> (ControlSnapshot, ControlIntent) {
        if now > lastActionUntil {
            lastAction = nil
        }

        guard !isPaused else {
            heldKeys.removeAll()
            lastDuckState = false
            resetArmExtensionState()
            return makeSnapshot(
                mode: .paused,
                poses: poses,
                heldKeys: [],
                details: "paused",
                currentMetrics: nil,
                ducking: false
            )
        }

        guard let pose = poses.first, let current = metrics(for: pose) else {
            heldKeys.removeAll()
            lastDuckState = false
            resetArmExtensionState()
            return makeSnapshot(
                mode: .waiting,
                poses: poses,
                heldKeys: [],
                details: "stand fully in frame",
                currentMetrics: nil,
                ducking: false
            )
        }

        guard let neutral = neutralMetrics else {
            calibrationSamples.append(current)
            if calibrationSamples.count >= calibrationSampleCount {
                neutralMetrics = BodyMetrics.average(calibrationSamples)
                calibrationSamples.removeAll()
                punchReadyAt = now + 0.7
            }

            return makeSnapshot(
                mode: .calibrating,
                poses: poses,
                heldKeys: [],
                details: "hold a neutral boxing stance",
                currentMetrics: current,
                ducking: false
            )
        }

        let ducking = isDucking(current: current, neutral: neutral)
        var taps: [GameKey] = []
        if ducking && !lastDuckState && now >= duckCooldownUntil {
            taps.append(.dodge)
            rememberAction("duck -> Space", now: now)
            duckCooldownUntil = now + 0.75
        }
        lastDuckState = ducking

        let guardActive = !ducking && isGuardPose(for: pose, metrics: current)
        var nextHeldKeys = ducking ? [] : movementKeys(current: current, neutral: neutral)
        if guardActive {
            nextHeldKeys.insert(.guardBlock)
        }

        let clicks: [MouseClick]
        if ducking || guardActive {
            resetArmExtensionState()
            clicks = []
        } else {
            clicks = now >= punchReadyAt ? punchClicks(for: pose, metrics: current, now: now) : []
        }
        heldKeys = nextHeldKeys

        let detail: String
        if ducking {
            detail = taps.isEmpty ? "ducking" : "tap Space"
        } else if guardActive {
            detail = "guard -> holding F"
        } else if let click = clicks.last {
            detail = click.rawValue
        } else if nextHeldKeys.isEmpty {
            detail = "lean or step for movement"
        } else {
            detail = "holding \(sortedKeyNames(nextHeldKeys))"
        }

        let result = makeSnapshot(
            mode: ducking ? .ducking : .active,
            poses: poses,
            heldKeys: nextHeldKeys,
            details: detail,
            currentMetrics: current,
            ducking: ducking
        )

        return (result.0, ControlIntent(heldKeys: nextHeldKeys, tappedKeys: taps, mouseClicks: clicks))
    }

    private func makeSnapshot(
        mode: ControlMode,
        poses: [BodyPose],
        heldKeys: Set<GameKey>,
        details: String,
        currentMetrics: BodyMetrics?,
        ducking: Bool
    ) -> (ControlSnapshot, ControlIntent) {
        let snapshot = ControlSnapshot(
            mode: mode,
            bodyCount: poses.count,
            heldKeys: heldKeys,
            lastAction: lastAction,
            details: details,
            canSendInput: InputDriver.hasAccessibilityPermission,
            neutralMetrics: neutralMetrics,
            currentMetrics: currentMetrics,
            ducking: ducking
        )
        return (snapshot, ControlIntent(heldKeys: heldKeys, tappedKeys: [], mouseClicks: []))
    }

    private func rememberAction(_ action: String, now: CFTimeInterval) {
        lastAction = action
        lastActionUntil = now + 1.0
    }

    private func isDucking(current: BodyMetrics, neutral: BodyMetrics) -> Bool {
        let headDrop = neutral.headPoint.y - current.headPoint.y
        let shoulderDrop = neutral.shoulderCenter.y - current.shoulderCenter.y
        let torsoCompression = current.torsoHeight / max(neutral.torsoHeight, 0.001)

        return headDrop > max(0.14, neutral.torsoHeight * 0.46)
            || shoulderDrop > max(0.12, neutral.torsoHeight * 0.40)
            || torsoCompression < 0.68
    }

    private func movementKeys(current: BodyMetrics, neutral: BodyMetrics) -> Set<GameKey> {
        var next: Set<GameKey> = []
        let lateralShift = current.torsoCenter.x - neutral.torsoCenter.x
        let torsoTilt = current.shoulderCenter.x - current.hipCenter.x
        let lateralIntent = lateralShift * 0.55 + torsoTilt * 0.90
        let lateralThreshold: CGFloat = (heldKeys.contains(.left) || heldKeys.contains(.right)) ? 0.033 : 0.050

        if lateralIntent < -lateralThreshold {
            next.insert(.left)
        } else if lateralIntent > lateralThreshold {
            next.insert(.right)
        }

        let scaleRatio = current.apparentScale / max(neutral.apparentScale, 0.001)
        let shoulderVerticalChange = current.shoulderCenter.y - neutral.shoulderCenter.y
        let forwardThreshold: CGFloat = heldKeys.contains(.forward) ? 0.055 : 0.085
        let backThreshold: CGFloat = heldKeys.contains(.back) ? 0.055 : 0.085

        if scaleRatio - 1.0 > forwardThreshold || shoulderVerticalChange < -0.060 {
            next.insert(.forward)
        } else if 1.0 - scaleRatio > backThreshold || shoulderVerticalChange > 0.060 {
            next.insert(.back)
        }

        return next
    }

    private func punchClicks(for pose: BodyPose, metrics: BodyMetrics, now: CFTimeInterval) -> [MouseClick] {
        var clicks: [MouseClick] = []

        for side in BodySide.allCases {
            guard
                let shoulder = pose.point(side.shoulder),
                let elbow = pose.point(side.elbow),
                let wrist = pose.point(side.wrist)
            else {
                lastArmExtended[side] = false
                continue
            }

            appendWristPoint(wrist, side: side, now: now)
            let shoulderDisplay = displayPoint(shoulder)
            let elbowDisplay = displayPoint(elbow)
            let wristDisplay = displayPoint(wrist)
            let elbowAngle = angleDegrees(shoulderDisplay, elbowDisplay, wristDisplay)
            let directReach = poseDistance(shoulderDisplay, wristDisplay)
            let armLength = poseDistance(shoulderDisplay, elbowDisplay) + poseDistance(elbowDisplay, wristDisplay)
            let extensionRatio = directReach / max(armLength, 0.001)
            let wristHighEnough = wristDisplay.y > metrics.hipCenter.y + metrics.torsoHeight * 0.08
            let longReach = directReach > metrics.shoulderWidth * 0.68
                || directReach > metrics.apparentScale * 0.58
            let veryStraight = elbowAngle > 158 && extensionRatio > 0.72

            let extended = elbowAngle > 134
                && extensionRatio > 0.62
                && (longReach || veryStraight)
                && wristHighEnough

            let wasExtended = lastArmExtended[side] ?? false
            if extended && !wasExtended && now >= (punchCooldownUntil[side] ?? 0) {
                clicks.append(side.click)
                rememberAction(side.actionName, now: now)
                punchCooldownUntil[side] = now + 0.36
            }

            lastArmExtended[side] = extended
        }

        return clicks
    }

    private func isGuardPose(for pose: BodyPose, metrics: BodyMetrics) -> Bool {
        guard
            let leftWristRaw = pose.point(.leftWrist),
            let rightWristRaw = pose.point(.rightWrist),
            let leftElbowRaw = pose.point(.leftElbow),
            let rightElbowRaw = pose.point(.rightElbow),
            let leftShoulderRaw = pose.point(.leftShoulder),
            let rightShoulderRaw = pose.point(.rightShoulder)
        else {
            return false
        }

        let leftWrist = displayPoint(leftWristRaw)
        let rightWrist = displayPoint(rightWristRaw)
        let leftElbow = displayPoint(leftElbowRaw)
        let rightElbow = displayPoint(rightElbowRaw)
        let leftShoulder = displayPoint(leftShoulderRaw)
        let rightShoulder = displayPoint(rightShoulderRaw)
        let shoulderMinX = min(leftShoulder.x, rightShoulder.x)
        let shoulderMaxX = max(leftShoulder.x, rightShoulder.x)
        let shoulderPadding = metrics.shoulderWidth * 0.55

        let leftWristNearFace = poseDistance(leftWrist, metrics.headPoint) < metrics.shoulderWidth * 1.15
        let rightWristNearFace = poseDistance(rightWrist, metrics.headPoint) < metrics.shoulderWidth * 1.15
        let wristsHigh = leftWrist.y > metrics.shoulderCenter.y - metrics.torsoHeight * 0.16
            && rightWrist.y > metrics.shoulderCenter.y - metrics.torsoHeight * 0.16
        let elbowsTucked = leftElbow.y < leftWrist.y + metrics.torsoHeight * 0.10
            && rightElbow.y < rightWrist.y + metrics.torsoHeight * 0.10
        let wristsInsideFrame = leftWrist.x > shoulderMinX - shoulderPadding
            && leftWrist.x < shoulderMaxX + shoulderPadding
            && rightWrist.x > shoulderMinX - shoulderPadding
            && rightWrist.x < shoulderMaxX + shoulderPadding
        let skeletonTight = poseDistance(leftWrist, rightWrist) < metrics.shoulderWidth * 1.55
            && poseDistance(leftElbow, rightElbow) < metrics.shoulderWidth * 1.95

        return leftWristNearFace
            && rightWristNearFace
            && wristsHigh
            && elbowsTucked
            && wristsInsideFrame
            && skeletonTight
    }

    private func resetArmExtensionState() {
        lastArmExtended = [.left: false, .right: false]
    }

    private func appendWristPoint(_ point: CGPoint, side: BodySide, now: CFTimeInterval) {
        var trail = wristTrails[side] ?? []
        trail.append(TimedPoint(time: now, point: point))
        trail = trail.filter { now - $0.time <= 0.34 }
        wristTrails[side] = trail
    }

    private func wristMovedQuickly(side: BodySide, current: CGPoint, scale: CGFloat, now: CFTimeInterval) -> Bool {
        guard let old = (wristTrails[side] ?? []).first(where: { now - $0.time >= 0.11 }) else {
            return false
        }
        return poseDistance(displayPoint(old.point), displayPoint(current)) / max(scale, 0.001) > 0.34
    }
}

private final class InputDriver {
    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    private let source = CGEventSource(stateID: .hidSystemState)
    private var heldKeys: Set<GameKey> = []

    func requestAccessibilityIfNeeded() {
        guard !Self.hasAccessibilityPermission else {
            return
        }

        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func updateHeldKeys(_ desiredKeys: Set<GameKey>) {
        guard Self.hasAccessibilityPermission else {
            releaseAll()
            return
        }

        for key in heldKeys.subtracting(desiredKeys) {
            post(key, keyDown: false)
        }

        for key in desiredKeys.subtracting(heldKeys) {
            post(key, keyDown: true)
        }

        heldKeys = desiredKeys
    }

    func tap(_ key: GameKey) {
        guard Self.hasAccessibilityPermission else {
            return
        }

        post(key, keyDown: true)
        Thread.sleep(forTimeInterval: 0.035)
        post(key, keyDown: false)
    }

    func click(_ click: MouseClick) {
        guard Self.hasAccessibilityPermission else {
            return
        }

        let location = CGEvent(source: source)?.location ?? CGPoint.zero
        let button: CGMouseButton = click == .left ? .left : .right
        let downType: CGEventType = click == .left ? .leftMouseDown : .rightMouseDown
        let upType: CGEventType = click == .left ? .leftMouseUp : .rightMouseUp

        CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: location, mouseButton: button)?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.030)
        CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: location, mouseButton: button)?.post(tap: .cghidEventTap)
    }

    func releaseAll() {
        for key in heldKeys {
            post(key, keyDown: false)
        }
        heldKeys.removeAll()
    }

    private func post(_ key: GameKey, keyDown: Bool) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key.keyCode, keyDown: keyDown) else {
            return
        }
        event.post(tap: .cghidEventTap)
    }
}

private final class BodyTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()

    private let request = VNDetectHumanBodyPoseRequest()
    private let imageContext = CIContext()
    private let queue = DispatchQueue(label: "local.codex.mac-boxing-body-control.camera")
    private let gestures = BoxingGestureController()
    private let input = InputDriver()
    private var lastFrameAt: CFTimeInterval = 0
    private var didStart = false
    private var isPaused = false

    var onFrame: ((CGImage) -> Void)?
    var onBodies: (([BodyPose], ControlSnapshot) -> Void)?

    func start() {
        guard !didStart else {
            return
        }
        didStart = true

        publish(poses: [], snapshot: ControlSnapshot(
            mode: .starting,
            bodyCount: 0,
            heldKeys: [],
            lastAction: nil,
            details: startupPermissionDetails(),
            canSendInput: InputDriver.hasAccessibilityPermission,
            neutralMetrics: nil,
            currentMetrics: nil,
            ducking: false
        ))

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard granted else {
                    self?.publishPermissionBlocked()
                    return
                }
                self?.configureAndStart()
            }
        case .denied, .restricted:
            publishPermissionBlocked()
        @unknown default:
            publishPermissionBlocked()
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self else {
                return
            }
            self.isPaused = paused
            if paused {
                self.input.releaseAll()
            }
        }
    }

    func resetCalibration() {
        queue.async { [weak self] in
            self?.gestures.resetCalibration()
            self?.input.releaseAll()
        }
    }

    func releaseAllKeys() {
        queue.async { [weak self] in
            self?.input.releaseAll()
        }
    }

    func stop() {
        queue.sync {
            input.releaseAll()
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func startupPermissionDetails() -> String {
        let cameraStatus: String
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraStatus = "camera:on"
        case .notDetermined:
            cameraStatus = "camera:ask"
        case .denied, .restricted:
            cameraStatus = "camera:off"
        @unknown default:
            cameraStatus = "camera:unknown"
        }

        return "\(cameraStatus) / \(InputDriver.hasAccessibilityPermission ? "AX:on" : "AX:off")"
    }

    private func publishPermissionBlocked() {
        publish(poses: [], snapshot: ControlSnapshot(
            mode: .blocked,
            bodyCount: 0,
            heldKeys: [],
            lastAction: nil,
            details: "camera permission blocked",
            canSendInput: InputDriver.hasAccessibilityPermission,
            neutralMetrics: nil,
            currentMetrics: nil,
            ducking: false
        ))
    }

    private func configureAndStart() {
        queue.async { [weak self] in
            guard let self else {
                return
            }

            self.session.beginConfiguration()
            self.session.sessionPreset = .medium

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(for: .video)
            else {
                self.session.commitConfiguration()
                self.publish(poses: [], snapshot: ControlSnapshot(
                    mode: .blocked,
                    bodyCount: 0,
                    heldKeys: [],
                    lastAction: nil,
                    details: "no camera found",
                    canSendInput: InputDriver.hasAccessibilityPermission,
                    neutralMetrics: nil,
                    currentMetrics: nil,
                    ducking: false
                ))
                return
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                }

                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: self.queue)

                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                }

                self.session.commitConfiguration()
                self.session.startRunning()
            } catch {
                self.session.commitConfiguration()
                self.publish(poses: [], snapshot: ControlSnapshot(
                    mode: .blocked,
                    bodyCount: 0,
                    heldKeys: [],
                    lastAction: nil,
                    details: "camera setup failed",
                    canSendInput: InputDriver.hasAccessibilityPermission,
                    neutralMetrics: nil,
                    currentMetrics: nil,
                    ducking: false
                ))
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastFrameAt >= cameraFrameLimit else {
            return
        }
        lastFrameAt = now

        publishFrame(from: sampleBuffer)

        let handler = VNImageRequestHandler(cmSampleBuffer: sampleBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
            let poses = (request.results ?? []).compactMap(makeBodyPose)
            let (snapshot, intent) = gestures.update(poses: poses, isPaused: isPaused, now: now)

            input.updateHeldKeys(intent.heldKeys)
            for key in intent.tappedKeys {
                input.tap(key)
            }
            for click in intent.mouseClicks {
                input.click(click)
            }

            publish(poses: poses, snapshot: snapshot)
        } catch {
            input.releaseAll()
            publish(poses: [], snapshot: ControlSnapshot(
                mode: .blocked,
                bodyCount: 0,
                heldKeys: [],
                lastAction: nil,
                details: "Vision body tracking failed",
                canSendInput: InputDriver.hasAccessibilityPermission,
                neutralMetrics: nil,
                currentMetrics: nil,
                ducking: false
            ))
        }
    }

    private func makeBodyPose(from observation: VNHumanBodyPoseObservation) -> BodyPose? {
        guard let recognizedPoints = try? observation.recognizedPoints(.all) else {
            return nil
        }

        var points: [VNHumanBodyPoseObservation.JointName: CGPoint] = [:]
        for (joint, point) in recognizedPoints where point.confidence >= minimumPointConfidence {
            points[joint] = point.location
        }

        return points.isEmpty ? nil : BodyPose(points: points)
    }

    private func publish(poses: [BodyPose], snapshot: ControlSnapshot) {
        DispatchQueue.main.async { [weak self] in
            self?.onBodies?(poses, snapshot)
        }
    }

    private func publishFrame(from sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = imageContext.createCGImage(image, from: image.extent) else {
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.onFrame?(cgImage)
        }
    }
}

private final class CameraPreviewView: NSView {
    var frameImage: CGImage? {
        didSet {
            needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()

        guard let frameImage, let context = NSGraphicsContext.current?.cgContext else {
            return
        }

        let imageSize = CGSize(width: frameImage.width, height: frameImage.height)
        let imageRect = aspectFitRect(contentSize: imageSize, in: bounds)

        context.saveGState()
        context.interpolationQuality = .high
        context.clip(to: bounds)

        if mirrorCameraFeed {
            context.translateBy(x: imageRect.midX, y: imageRect.midY)
            context.scaleBy(x: -1, y: 1)
            context.draw(
                frameImage,
                in: CGRect(x: -imageRect.width / 2, y: -imageRect.height / 2, width: imageRect.width, height: imageRect.height)
            )
        } else {
            context.draw(frameImage, in: imageRect)
        }

        context.restoreGState()
    }
}

private final class BodyOverlayView: NSView {
    var videoFrameSize: CGSize? {
        didSet {
            needsDisplay = true
        }
    }

    var poses: [BodyPose] = [] {
        didSet {
            needsDisplay = true
        }
    }

    var snapshot: ControlSnapshot? {
        didSet {
            needsDisplay = true
        }
    }

    private let chains: [[VNHumanBodyPoseObservation.JointName]] = [
        [.neck, .leftShoulder, .leftElbow, .leftWrist],
        [.neck, .rightShoulder, .rightElbow, .rightWrist],
        [.leftShoulder, .rightShoulder],
        [.leftShoulder, .leftHip, .leftKnee, .leftAnkle],
        [.rightShoulder, .rightHip, .rightKnee, .rightAnkle],
        [.leftHip, .rightHip],
        [.neck, .nose]
    ]

    override var isOpaque: Bool {
        false
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()

        drawNeutralGuide()

        for (index, pose) in poses.enumerated() {
            drawPose(pose, color: index == 0 ? .systemCyan : .systemPink)
        }
    }

    private func drawNeutralGuide() {
        guard let snapshot, let neutral = snapshot.neutralMetrics else {
            return
        }

        let center = convertNormalizedPoint(neutral.torsoCenter)
        let current = snapshot.currentMetrics.map { convertNormalizedPoint($0.torsoCenter) }
        let radius = max(neutral.apparentScale * videoRect().width * 0.20, 28)

        let guide = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        NSColor.black.withAlphaComponent(0.30).setFill()
        NSBezierPath(ovalIn: guide).fill()

        NSColor.systemGreen.withAlphaComponent(0.90).setStroke()
        let crosshair = NSBezierPath()
        crosshair.lineWidth = 2.5
        crosshair.move(to: CGPoint(x: center.x - 20, y: center.y))
        crosshair.line(to: CGPoint(x: center.x + 20, y: center.y))
        crosshair.move(to: CGPoint(x: center.x, y: center.y - 20))
        crosshair.line(to: CGPoint(x: center.x, y: center.y + 20))
        crosshair.stroke()

        if let current {
            let line = NSBezierPath()
            line.lineWidth = 5
            line.lineCapStyle = .round
            line.move(to: center)
            line.line(to: current)
            NSColor.systemYellow.withAlphaComponent(0.86).setStroke()
            line.stroke()
        }

        drawMovementBadges(around: center, heldKeys: snapshot.heldKeys)
    }

    private func drawMovementBadges(around center: CGPoint, heldKeys: Set<GameKey>) {
        let positions: [(GameKey, CGPoint)] = [
            (.forward, CGPoint(x: center.x, y: center.y + 66)),
            (.back, CGPoint(x: center.x, y: center.y - 66)),
            (.left, CGPoint(x: center.x - 66, y: center.y)),
            (.right, CGPoint(x: center.x + 66, y: center.y))
        ]

        for (key, point) in positions {
            let active = heldKeys.contains(key)
            let rect = CGRect(x: point.x - 19, y: point.y - 16, width: 38, height: 32)
            let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            (active ? NSColor.systemGreen : NSColor.black.withAlphaComponent(0.50)).setFill()
            path.fill()
            drawCenteredText(key.rawValue, in: rect, color: active ? .black : .white)
        }
    }

    private func drawPose(_ pose: BodyPose, color: NSColor) {
        color.withAlphaComponent(0.88).setStroke()

        for chain in chains {
            let path = NSBezierPath()
            path.lineWidth = 5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round

            var started = false
            for joint in chain {
                guard let point = pose.point(joint) else {
                    continue
                }
                let converted = convertVisionPoint(point)
                if started {
                    path.line(to: converted)
                } else {
                    path.move(to: converted)
                    started = true
                }
            }
            path.stroke()
        }

        for (joint, point) in pose.points {
            let converted = convertVisionPoint(point)
            let radius: CGFloat = isWristJoint(joint) ? 8 : 5.5
            let dot = NSBezierPath(ovalIn: CGRect(x: converted.x - radius, y: converted.y - radius, width: radius * 2, height: radius * 2))
            NSColor.white.withAlphaComponent(0.95).setFill()
            dot.fill()
        }

        drawPunchLabels(for: pose)
        drawDuckLabel()
        drawGuardLabel()
    }

    private func drawPunchLabels(for pose: BodyPose) {
        if let leftWrist = pose.point(.leftWrist) {
            drawTag("L jab = R click", at: offsetPoint(convertVisionPoint(leftWrist), x: 12, y: 14), color: .systemOrange)
        }
        if let rightWrist = pose.point(.rightWrist) {
            drawTag("R straight = L click", at: offsetPoint(convertVisionPoint(rightWrist), x: 12, y: 14), color: .systemYellow)
        }
    }

    private func drawDuckLabel() {
        guard let snapshot, snapshot.ducking, let metrics = snapshot.currentMetrics else {
            return
        }

        let point = convertNormalizedPoint(metrics.headPoint)
        drawTag("SPACE", at: offsetPoint(point, x: 18, y: 10), color: .systemGreen)
    }

    private func drawGuardLabel() {
        guard let snapshot,
              snapshot.heldKeys.contains(.guardBlock),
              let metrics = snapshot.currentMetrics
        else {
            return
        }

        let point = convertNormalizedPoint(metrics.headPoint)
        drawTag("F GUARD", at: offsetPoint(point, x: -58, y: 34), color: .systemGreen)
    }

    private func isWristJoint(_ joint: VNHumanBodyPoseObservation.JointName) -> Bool {
        joint == .leftWrist || joint == .rightWrist
    }

    private func offsetPoint(_ point: CGPoint, x: CGFloat, y: CGFloat) -> CGPoint {
        CGPoint(x: point.x + x, y: point.y + y)
    }

    private func drawTag(_ text: String, at point: CGPoint, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .bold),
            .foregroundColor: NSColor.black,
            .backgroundColor: color
        ]
        (text as NSString).draw(at: point, withAttributes: attributes)
    }

    private func drawCenteredText(_ text: String, in rect: CGRect, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 15, weight: .bold),
            .foregroundColor: color
        ]
        let string = text as NSString
        let size = string.size(withAttributes: attributes)
        string.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }

    private func convertVisionPoint(_ point: CGPoint) -> CGPoint {
        convertNormalizedPoint(displayPoint(point))
    }

    private func convertNormalizedPoint(_ point: CGPoint) -> CGPoint {
        let rect = videoRect()
        return CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
    }

    private func videoRect() -> CGRect {
        aspectFitRect(contentSize: videoFrameSize ?? bounds.size, in: bounds)
    }
}

private final class StatusOverlayView: NSView {
    private let titleLabel = NSTextField(labelWithString: "Mac Boxing Body Control")
    private let modeLabel = NSTextField(labelWithString: "starting")
    private let keysLabel = NSTextField(labelWithString: "keys: none")
    private let detailLabel = NSTextField(labelWithString: "camera + accessibility permission required")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.52).cgColor
        layer?.cornerRadius = 10

        [titleLabel, modeLabel, keysLabel, detailLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.textColor = .white
            $0.lineBreakMode = .byTruncatingTail
            addSubview($0)
        }

        titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
        modeLabel.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        keysLabel.font = .monospacedSystemFont(ofSize: 13, weight: .bold)
        keysLabel.textColor = NSColor.systemGreen
        detailLabel.font = .systemFont(ofSize: 12, weight: .medium)
        detailLabel.textColor = NSColor.white.withAlphaComponent(0.78)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            modeLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            modeLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            modeLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            keysLabel.topAnchor.constraint(equalTo: modeLabel.bottomAnchor, constant: 4),
            keysLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            keysLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            detailLabel.topAnchor.constraint(equalTo: keysLabel.bottomAnchor, constant: 4),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            detailLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ snapshot: ControlSnapshot) {
        let access = snapshot.canSendInput ? "AX:on" : "AX:off"
        modeLabel.stringValue = "\(snapshot.bodyCount) body / \(snapshot.mode.rawValue) / \(access)"
        keysLabel.stringValue = "keys: \(sortedKeyNames(snapshot.heldKeys))"
        let action = snapshot.lastAction.map { " / \($0)" } ?? ""
        detailLabel.stringValue = "\(snapshot.details)\(action)"
    }
}

private final class ControlPanelView: NSView {
    var onEnableAccessibility: (() -> Void)?
    var onResetCalibration: (() -> Void)?
    var onReleaseKeys: (() -> Void)?
    var onTogglePause: (() -> Void)?

    private let accessLabel = NSTextField(labelWithString: "AX:checking")
    private let pauseButton = NSButton(title: "Pause", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.52).cgColor
        layer?.cornerRadius = 10

        let enableButton = makeButton(title: "Enable AX", action: #selector(enableAccessibility))
        let resetButton = makeButton(title: "Reset Pose", action: #selector(resetCalibration))
        let releaseButton = makeButton(title: "Release", action: #selector(releaseKeys))

        pauseButton.target = self
        pauseButton.action = #selector(togglePause)
        pauseButton.bezelStyle = .rounded
        pauseButton.font = .systemFont(ofSize: 13, weight: .semibold)

        let buttonStack = NSStackView(views: [enableButton, resetButton, releaseButton, pauseButton])
        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 8
        buttonStack.distribution = .fillEqually

        accessLabel.translatesAutoresizingMaskIntoConstraints = false
        accessLabel.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        accessLabel.textColor = .white
        accessLabel.lineBreakMode = .byTruncatingTail

        [buttonStack, accessLabel].forEach {
            addSubview($0)
        }

        NSLayoutConstraint.activate([
            buttonStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            buttonStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            buttonStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            buttonStack.heightAnchor.constraint(equalToConstant: 30),
            accessLabel.topAnchor.constraint(equalTo: buttonStack.bottomAnchor, constant: 8),
            accessLabel.leadingAnchor.constraint(equalTo: buttonStack.leadingAnchor),
            accessLabel.trailingAnchor.constraint(equalTo: buttonStack.trailingAnchor),
            accessLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAccessibilityStatus(_ status: String) {
        accessLabel.stringValue = status
    }

    func setPaused(_ paused: Bool) {
        pauseButton.title = paused ? "Resume" : "Pause"
    }

    private func makeButton(title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 13, weight: .semibold)
        return button
    }

    @objc private func enableAccessibility() {
        onEnableAccessibility?()
    }

    @objc private func resetCalibration() {
        onResetCalibration?()
    }

    @objc private func releaseKeys() {
        onReleaseKeys?()
    }

    @objc private func togglePause() {
        onTogglePause?()
    }
}

private final class RootViewController: NSViewController {
    var onPauseChanged: ((Bool) -> Void)?

    private let tracker: BodyTracker
    private let input = InputDriver()
    private let previewView = CameraPreviewView()
    private let overlayView = BodyOverlayView()
    private let statusView = StatusOverlayView()
    private let controlPanel = ControlPanelView()
    private var accessibilityTimer: Timer?
    private var isPaused = false

    init(tracker: BodyTracker) {
        self.tracker = tracker
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        view = root

        [previewView, overlayView, controlPanel, statusView].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }

        NSLayoutConstraint.activate([
            previewView.topAnchor.constraint(equalTo: root.topAnchor),
            previewView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            previewView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            previewView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            overlayView.topAnchor.constraint(equalTo: root.topAnchor),
            overlayView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            overlayView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            controlPanel.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            controlPanel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            controlPanel.widthAnchor.constraint(equalToConstant: 440),
            statusView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            statusView.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -18),
            statusView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            statusView.widthAnchor.constraint(equalToConstant: 430)
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        tracker.onFrame = { [weak self] frameImage in
            self?.previewView.frameImage = frameImage
            self?.overlayView.videoFrameSize = CGSize(width: frameImage.width, height: frameImage.height)
        }
        tracker.onBodies = { [weak self] poses, snapshot in
            self?.overlayView.poses = poses
            self?.overlayView.snapshot = snapshot
            self?.statusView.update(snapshot)
        }

        controlPanel.onEnableAccessibility = { [weak self] in
            self?.enableAccessibility()
        }
        controlPanel.onResetCalibration = { [weak self] in
            self?.tracker.resetCalibration()
        }
        controlPanel.onReleaseKeys = { [weak self] in
            self?.tracker.releaseAllKeys()
        }
        controlPanel.onTogglePause = { [weak self] in
            self?.togglePause()
        }

        refreshAccessibilityStatus()
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.refreshAccessibilityStatus()
        }

        tracker.start()
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        controlPanel.setPaused(paused)
        tracker.setPaused(paused)
    }

    private func togglePause() {
        let nextValue = !isPaused
        setPaused(nextValue)
        onPauseChanged?(nextValue)
    }

    private func enableAccessibility() {
        input.requestAccessibilityIfNeeded()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshAccessibilityStatus(prefix: "open Settings")
    }

    private func refreshAccessibilityStatus(prefix: String? = nil) {
        let access = InputDriver.hasAccessibilityPermission ? "AX:on" : "AX:off"
        controlPanel.setAccessibilityStatus(prefix.map { "\(access) / \($0)" } ?? access)
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let tracker = BodyTracker()
    private var window: NSWindow?
    private var rootController: RootViewController?
    private var statusItem: NSStatusItem?
    private var pauseMenuItem: NSMenuItem?
    private var isPaused = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        createStatusItem()
        showDebugWindow()
    }

    func applicationWillTerminate(_ notification: Notification) {
        tracker.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDebugWindow()
        return true
    }

    private func createStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Boxing"

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Debug Window", action: #selector(showDebugWindowFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Reset Neutral Pose", action: #selector(resetCalibrationFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Release Keys", action: #selector(releaseKeysFromMenu), keyEquivalent: ""))
        let pause = NSMenuItem(title: "Pause", action: #selector(togglePauseFromMenu), keyEquivalent: "")
        menu.addItem(pause)
        menu.addItem(NSMenuItem(title: "Request Accessibility Permission", action: #selector(requestAccessibilityFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }

        pauseMenuItem = pause
        item.menu = menu
        statusItem = item
    }

    private func showDebugWindow() {
        if let window {
            window.orderFrontRegardless()
            return
        }

        let controller = RootViewController(tracker: tracker)
        controller.onPauseChanged = { [weak self] paused in
            self?.isPaused = paused
            self?.pauseMenuItem?.title = paused ? "Resume" : "Pause"
        }
        controller.setPaused(isPaused)

        let frame = NSRect(x: 220, y: 160, width: 1020, height: 680)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        window.title = "Mac Boxing Body Control"
        window.minSize = NSSize(width: 800, height: 540)
        window.setFrame(frame, display: true)
        window.contentViewController = controller
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        rootController = controller
        self.window = window
    }

    @objc private func showDebugWindowFromMenu() {
        showDebugWindow()
    }

    @objc private func resetCalibrationFromMenu() {
        tracker.resetCalibration()
    }

    @objc private func releaseKeysFromMenu() {
        tracker.releaseAllKeys()
    }

    @objc private func togglePauseFromMenu() {
        isPaused.toggle()
        pauseMenuItem?.title = isPaused ? "Resume" : "Pause"
        rootController?.setPaused(isPaused)
        tracker.setPaused(isPaused)
    }

    @objc private func requestAccessibilityFromMenu() {
        InputDriver().requestAccessibilityIfNeeded()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let application = NSApplication.shared
private let delegate = AppDelegate()
application.delegate = delegate
application.run()
