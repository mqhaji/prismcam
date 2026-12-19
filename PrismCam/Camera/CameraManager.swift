@preconcurrency import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Lenses & Telemetry

enum CameraLens: String, CaseIterable, Identifiable, Sendable {
    case ultraWide = "0.5×"
    case wide = "1×"
    case telephoto = "3×"
    case front = "Front"

    var id: String { rawValue }

    /// Viewfinder pill label: only the active lens carries the "×", as in the Camera app.
    func pillLabel(isActive: Bool) -> String {
        isActive ? rawValue : rawValue.replacingOccurrences(of: "×", with: "")
    }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide: return .builtInWideAngleCamera
        case .telephoto: return .builtInTelephotoCamera
        case .front: return .builtInTrueDepthCamera
        }
    }

    var position: AVCaptureDevice.Position {
        self == .front ? .front : .back
    }
}

struct LiveTelemetry: Equatable, Sendable {
    var iso: Float = 100
    var shutterSeconds: Double = 1.0 / 120.0
    var isRAWActive: Bool = true
    var rawFormatLabel: String = "Bayer RAW"
    var is10BitPreview: Bool = false

    var shutterDisplay: String {
        if shutterSeconds <= 0 { return "—" }
        if shutterSeconds >= 0.5 {
            return String(format: "%.1fs", shutterSeconds)
        }
        let denom = max(1, Int(round(1.0 / shutterSeconds)))
        return "1/\(denom)"
    }

    /// True when both show the same ISO and shutter readout, however slightly the raw values differ.
    func showsSameExposure(as other: LiveTelemetry) -> Bool {
        Int(iso) == Int(other.iso) && shutterDisplay == other.shutterDisplay
    }
}

// MARK: - Live Frame Handoff

/// Thread-safe holder for the latest live camera CVPixelBuffer (zero-allocation frame handoff to Metal).
final class LiveFrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var isHLG10Bit: Bool = false
    private var isFrontCamera: Bool = false
    /// Counts every frame ever delivered. Survives `clear()`, so a new frame never looks like an old one.
    private var generation: UInt64 = 0

    func update(pixelBuffer: CVPixelBuffer, isHLG10Bit: Bool, isFrontCamera: Bool) {
        lock.lock()
        generation += 1
        self.buffer = pixelBuffer
        self.isHLG10Bit = isHLG10Bit
        self.isFrontCamera = isFrontCamera
        lock.unlock()
    }

    /// Returns the held camera surface to the capture pool.
    func clear() {
        lock.lock()
        buffer = nil
        lock.unlock()
    }

    func latest() -> (buffer: CVPixelBuffer, isHLG10Bit: Bool, isFrontCamera: Bool, generation: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard let buf = buffer else { return nil }
        return (buf, isHLG10Bit, isFrontCamera, generation)
    }
}

// MARK: - Restart Limiter

/// Allows a few restarts after capture session errors, but no endless loop on a camera that keeps failing.
struct RestartLimiter {
    static let maxRestarts = 3
    static let window: Duration = .seconds(30)

    private var restarts: [ContinuousClock.Instant] = []

    /// Records and allows a restart at `now`, unless `maxRestarts` already happened within `window`.
    mutating func allowRestart(at now: ContinuousClock.Instant) -> Bool {
        restarts.removeAll { now - $0 >= Self.window }
        guard restarts.count < Self.maxRestarts else { return false }
        restarts.append(now)
        return true
    }
}

// MARK: - Session Controller

/// Non-main-actor controller owning AVFoundation session state strictly on `sessionQueue`.
private final class CaptureSessionController: @unchecked Sendable {
    let session = AVCaptureSession()
    let sessionQueue = DispatchQueue(label: "com.prismcam.session", qos: .userInitiated)
    let videoQueue = DispatchQueue(label: "com.prismcam.video", qos: .userInteractive)
    let photoOutput = AVCapturePhotoOutput()
    let videoOutput = AVCaptureVideoDataOutput()

    var currentInput: AVCaptureDeviceInput?
    var currentDevice: AVCaptureDevice?
    var currentCaptureMode: RAWCaptureMode = .bayerRAW
    var isCurrentPreview10Bit = false
    var isConfigured = false
    /// True between `CameraManager.start` and `stop`, also while iOS interrupts the session.
    var shouldBeRunning = false
    var restartLimiter = RestartLimiter()

    // MARK: - Exposure & Focus

    func readExposureSnapshot() -> (iso: Float, shutterSeconds: Double)? {
        guard let dev = currentDevice else { return nil }
        return (dev.iso, CMTimeGetSeconds(dev.exposureDuration))
    }

    /// Bumped on every focus / exposure request so a pending deferred lock is dropped when superseded.
    private var focusRequestID = 0

    /// Focuses and meters at `point`; with `lock`, both stay fixed once they have settled there.
    func focusAndExpose(at point: CGPoint, lock: Bool) {
        focusRequestID += 1
        guard let dev = currentDevice, (try? dev.lockForConfiguration()) != nil else { return }
        defer { dev.unlockForConfiguration() }

        if dev.isFocusPointOfInterestSupported {
            dev.focusPointOfInterest = point
        }
        let focusMode: AVCaptureDevice.FocusMode = lock ? .autoFocus : .continuousAutoFocus
        if dev.isFocusModeSupported(focusMode) {
            dev.focusMode = focusMode
        }

        if dev.isExposurePointOfInterestSupported {
            dev.exposurePointOfInterest = point
        }
        if lock && dev.isExposureModeSupported(.autoExpose) {
            dev.exposureMode = .autoExpose
        } else if dev.isExposureModeSupported(.continuousAutoExposure) {
            dev.exposureMode = .continuousAutoExposure
            if lock {
                // No one-shot metering on this camera: meter continuously, then lock once settled.
                lockExposureWhenSettled(device: dev, requestID: focusRequestID, attemptsLeft: 10)
            }
        }
    }

    private func lockExposureWhenSettled(device: AVCaptureDevice, requestID: Int, attemptsLeft: Int) {
        sessionQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, requestID == self.focusRequestID, device === self.currentDevice else { return }
            if device.isAdjustingExposure && attemptsLeft > 0 {
                self.lockExposureWhenSettled(device: device, requestID: requestID, attemptsLeft: attemptsLeft - 1)
                return
            }
            guard device.isExposureModeSupported(.locked), (try? device.lockForConfiguration()) != nil else { return }
            device.exposureMode = .locked
            device.unlockForConfiguration()
        }
    }

    // MARK: - Lens & Format Configuration

    func discoverAvailableLenses() -> [CameraLens] {
        var found: [CameraLens] = []
        for lens in [CameraLens.ultraWide, .wide, .telephoto] {
            if AVCaptureDevice.default(lens.deviceType, for: .video, position: lens.position) != nil {
                found.append(lens)
            }
        }
        return found.isEmpty ? [.wide] : found
    }

    /// Swaps in the camera for `lens`. The first call also sets up the session's preset and outputs.
    func attachLens(_ lens: CameraLens) -> (error: String?, status: (isRAW: Bool, label: String, is10Bit: Bool)) {
        let device =
            AVCaptureDevice.default(lens.deviceType, for: .video, position: lens.position)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: lens.position)
            ?? AVCaptureDevice.default(for: .video)
        guard let device else {
            return ("No camera device available.", (false, "Unavailable", false))
        }

        var errorMsg: String?
        session.beginConfiguration()
        if session.outputs.isEmpty {
            addOutputs()
        }
        if let existing = currentInput {
            session.removeInput(existing)
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) {
                session.addInput(input)
                currentInput = input
                currentDevice = device
            }
        } catch {
            errorMsg = "Failed to switch lens: \(error.localizedDescription)"
        }
        enableProRAWIfSupported()
        for output in [videoOutput, photoOutput] {
            if let conn = output.connection(with: .video), conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }
        }
        session.commitConfiguration()

        // The photo preset picks the camera's `activeFormat` only now. Support for ProRAW, video HDR, and
        // 10-bit frames all depend on it, so read before the commit they describe the wrong format.
        enableProRAWIfSupported()
        configurePreview(for: device)
        return (errorMsg, configurePhotoOutput())
    }

    private func addOutputs() {
        session.sessionPreset = .photo
        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .quality
        }
        videoOutput.alwaysDiscardsLateVideoFrames = true
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }
    }

    /// Keeps ProRAW enabled alongside Bayer RAW so switching capture modes requires zero mid-capture
    /// pipeline reconfiguration.
    private func enableProRAWIfSupported() {
        if photoOutput.isAppleProRAWSupported && !photoOutput.isAppleProRAWEnabled {
            photoOutput.isAppleProRAWEnabled = true
        }
    }

    /// Delivers 10-bit HLG frames while the camera streams video HDR, else BGRA. Needs the committed
    /// `activeFormat`, and touches only what differs: each change rebuilds the running capture pipeline.
    private func configurePreview(for device: AVCaptureDevice) {
        let wantsHDR =
            device.activeFormat.isVideoHDRSupported
            && videoOutput.availableVideoPixelFormatTypes.contains(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        if (try? device.lockForConfiguration()) != nil {
            device.automaticallyAdjustsVideoHDREnabled = false
            if device.isVideoHDREnabled != wantsHDR {
                device.isVideoHDREnabled = wantsHDR
            }
            // Device state outlives the session input, while the EV slider restarts at 0 on every lens.
            device.setExposureTargetBias(0)
            device.unlockForConfiguration()
        }
        isCurrentPreview10Bit = wantsHDR && device.isVideoHDREnabled

        let formatKey = kCVPixelBufferPixelFormatTypeKey as String
        let pixelFormat =
            isCurrentPreview10Bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        if videoOutput.videoSettings?[formatKey] as? OSType != pixelFormat {
            session.beginConfiguration()
            videoOutput.videoSettings = [formatKey: pixelFormat]
            session.commitConfiguration()
        }
    }

    func configurePhotoOutput() -> (isRAW: Bool, label: String, is10Bit: Bool) {
        let wantProRAW =
            (currentCaptureMode == .linearProRAW)
            && photoOutput.isAppleProRAWSupported
            && photoOutput.isAppleProRAWEnabled

        let rawFormats = photoOutput.availableRawPhotoPixelFormatTypes
        let hasBayer = rawFormats.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
        let hasProRAW = rawFormats.contains { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let label: String
        let isRAW: Bool
        if wantProRAW && hasProRAW {
            label = "Linear ProRAW"
            isRAW = true
        } else if hasBayer {
            label = "Bayer RAW"
            isRAW = true
        } else if hasProRAW {
            label = "Linear ProRAW"
            isRAW = true
        } else {
            label = "SDR Fallback"
            isRAW = false
        }
        return (isRAW, label, isCurrentPreview10Bit)
    }
}

// MARK: - Camera Manager

/// Manages AVFoundation capture on iPhone 13 Pro:
/// - True single-frame Bayer RAW (zero Apple processing) or Linear ProRAW
/// - 0.5× / 1× / 3× rear lens switching + front fallback
/// - Tap-to-focus/expose, EV bias slider, AE/AF lock, flash
/// - 60fps video output feeding the Metal EDR Prism viewfinder
@MainActor
final class CameraManager: NSObject, ObservableObject {
    @Published private(set) var activeLens: CameraLens = .wide
    @Published private(set) var availableLenses: [CameraLens] = [.ultraWide, .wide, .telephoto]
    @Published private(set) var isCapturing = false
    @Published private(set) var isProcessing = false
    @Published private(set) var flashMode: AVCaptureDevice.FlashMode = .off
    @Published private(set) var exposureBiasEV: Float = 0.0
    @Published private(set) var isAEAFLocked = false
    @Published private(set) var telemetry = LiveTelemetry()
    @Published private(set) var authorizationDenied = false
    @Published private(set) var statusBanner: String?
    @Published var lastErrorMessage: String?

    let frameBox = LiveFrameBox()
    var onCaptureCompleted: ((CapturedPhotoRecord) -> Void)?

    private let controller = CaptureSessionController()
    private var pendingCaptureSettings: PrismSettings?
    private var telemetryTimer: Timer?
    /// Main-actor mirror of the controller's `shouldBeRunning`.
    private var isStarted = false
    /// Clears the current status banner after its display time.
    private var bannerTask: Task<Void, Never>?

    private let rawProcessor = RAWProcessor()
    private let photoExporter = PhotoExporter()

    override init() {
        super.init()
        observeSession()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Session Lifecycle

    func start(captureMode: RAWCaptureMode) {
        isStarted = true
        let ctrl = controller
        ctrl.sessionQueue.async {
            ctrl.shouldBeRunning = true
            ctrl.currentCaptureMode = captureMode
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRunIfNeeded()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    if granted {
                        self.configureAndRunIfNeeded()
                    } else {
                        self.authorizationDenied = true
                    }
                }
            }
        default:
            authorizationDenied = true
        }
    }

    func stop() {
        isStarted = false
        suspendLiveState()
        let ctrl = controller
        let frameBox = frameBox
        ctrl.sessionQueue.async {
            ctrl.shouldBeRunning = false
            if ctrl.session.isRunning {
                ctrl.session.stopRunning()
            }
            // On the delivery queue, so a frame already in flight cannot refill the box afterwards.
            ctrl.videoQueue.async {
                frameBox.clear()
            }
        }
    }

    // MARK: - Camera Controls

    func updateCaptureMode(_ mode: RAWCaptureMode) {
        let ctrl = controller
        ctrl.sessionQueue.async { [weak self] in
            guard ctrl.currentCaptureMode != mode else { return }
            ctrl.currentCaptureMode = mode
            let status = ctrl.configurePhotoOutput()
            Task { @MainActor [weak self] in
                self?.applyFormatStatus(status)
            }
        }
    }

    func switchLens(to lens: CameraLens) {
        guard lens != activeLens else { return }
        activeLens = lens
        isAEAFLocked = false
        exposureBiasEV = 0.0
        let ctrl = controller
        ctrl.sessionQueue.async { [weak self] in
            // Device state outlives the session input: release any AE/AF lock on the outgoing lens so
            // it is not still locked when switched back to.
            ctrl.focusAndExpose(at: CGPoint(x: 0.5, y: 0.5), lock: false)
            let res = ctrl.attachLens(lens)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let err = res.error { self.lastErrorMessage = err }
                self.applyFormatStatus(res.status)
            }
        }
    }

    func setExposureBias(_ ev: Float) {
        exposureBiasEV = ev
        let ctrl = controller
        ctrl.sessionQueue.async {
            guard let dev = ctrl.currentDevice else { return }
            let clamped = max(dev.minExposureTargetBias, min(dev.maxExposureTargetBias, ev))
            do {
                try dev.lockForConfiguration()
                dev.setExposureTargetBias(clamped)
                dev.unlockForConfiguration()
            } catch {}
        }
    }

    func focusAndExpose(atNormalizedPoint point: CGPoint, lock: Bool = false) {
        isAEAFLocked = lock
        let ctrl = controller
        ctrl.sessionQueue.async {
            ctrl.focusAndExpose(at: point, lock: lock)
        }
    }

    /// Returns to continuous focus and exposure, metered at the center of the frame.
    func unlockAEAF() {
        focusAndExpose(atNormalizedPoint: CGPoint(x: 0.5, y: 0.5), lock: false)
    }

    func cycleFlashMode() {
        switch flashMode {
        case .off: flashMode = .auto
        case .auto: flashMode = .on
        case .on: flashMode = .off
        @unknown default: flashMode = .off
        }
    }

    // MARK: - Photo Capture

    func capturePhoto(settings: PrismSettings) {
        guard !isCapturing else { return }
        isCapturing = true
        pendingCaptureSettings = settings
        lastErrorMessage = nil

        let desiredFlash = flashMode
        let mode = settings.captureMode
        let ctrl = controller
        let delegate: AVCapturePhotoCaptureDelegate = self

        ctrl.sessionQueue.async { [weak self] in
            // Interrupted or still starting up: AVFoundation would raise an exception or never answer.
            guard ctrl.session.isRunning, ctrl.photoOutput.connection(with: .video)?.isActive == true else {
                Task { @MainActor [weak self] in
                    self?.isCapturing = false
                    self?.lastErrorMessage = "The camera isn't available right now."
                }
                return
            }
            ctrl.currentCaptureMode = mode
            let status = ctrl.configurePhotoOutput()
            Task { @MainActor [weak self] in
                self?.applyFormatStatus(status)
            }

            let photoSettings: AVCapturePhotoSettings
            let rawFormats = ctrl.photoOutput.availableRawPhotoPixelFormatTypes

            let selectedRawFormat: OSType?
            if mode == .linearProRAW,
                ctrl.photoOutput.isAppleProRAWSupported,
                ctrl.photoOutput.isAppleProRAWEnabled
            {
                selectedRawFormat =
                    rawFormats.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
                    ?? rawFormats.first
            } else {
                // Pure single-frame Bayer RAW — ZERO Apple computational fusion!
                selectedRawFormat =
                    rawFormats.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
                    ?? rawFormats.first
            }

            if let rawFmt = selectedRawFormat {
                photoSettings = AVCapturePhotoSettings(rawPixelFormatType: rawFmt)
                // AVFoundation requires `.speed` for Bayer RAW (setting `.quality` throws NSInvalidArgumentException).
                if AVCapturePhotoOutput.isBayerRAWPixelFormat(rawFmt) {
                    photoSettings.photoQualityPrioritization = .speed
                } else {
                    photoSettings.photoQualityPrioritization = ctrl.photoOutput.maxPhotoQualityPrioritization
                }
            } else {
                photoSettings = AVCapturePhotoSettings()
                photoSettings.photoQualityPrioritization = ctrl.photoOutput.maxPhotoQualityPrioritization
            }

            if ctrl.photoOutput.supportedFlashModes.contains(desiredFlash) {
                photoSettings.flashMode = desiredFlash
            }

            ctrl.photoOutput.capturePhoto(with: photoSettings, delegate: delegate)
        }
    }

    // MARK: - Private Setup

    private func configureAndRunIfNeeded() {
        let ctrl = controller
        let initialLens = activeLens
        let videoDelegate: AVCaptureVideoDataOutputSampleBufferDelegate = self

        ctrl.sessionQueue.async { [weak self] in
            // Stopped again in the meantime, e.g. while the camera permission alert was up.
            guard ctrl.shouldBeRunning else { return }
            var discoveredLenses: [CameraLens]?
            var initialStatus: (isRAW: Bool, label: String, is10Bit: Bool)?
            var initialError: String?

            if !ctrl.isConfigured {
                discoveredLenses = ctrl.discoverAvailableLenses()
                ctrl.videoOutput.setSampleBufferDelegate(videoDelegate, queue: ctrl.videoQueue)
                let attachResult = ctrl.attachLens(initialLens)
                initialError = attachResult.error
                initialStatus = attachResult.status
                ctrl.isConfigured = true
            }

            if !ctrl.session.isRunning {
                ctrl.session.startRunning()
            }

            let finalLenses = discoveredLenses
            let finalStatus = initialStatus
            let finalError = initialError

            Task { @MainActor [weak self] in
                guard let self else { return }
                if let lenses = finalLenses { self.availableLenses = lenses }
                if let err = finalError { self.lastErrorMessage = err }
                if let st = finalStatus { self.applyFormatStatus(st) }
                self.startTelemetryPolling()
            }
        }
    }

    private func applyFormatStatus(_ status: (isRAW: Bool, label: String, is10Bit: Bool)) {
        var next = telemetry
        next.isRAWActive = status.isRAW
        next.rawFormatLabel = status.label
        next.is10BitPreview = status.is10Bit
        if next != telemetry {
            telemetry = next
        }
    }

    private func startTelemetryPolling() {
        guard isStarted else { return }
        telemetryTimer?.invalidate()
        let ctrl = controller
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard self != nil else { return }
            ctrl.sessionQueue.async { [weak self] in
                guard let snap = ctrl.readExposureSnapshot() else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    var next = self.telemetry
                    next.iso = snap.iso
                    next.shutterSeconds = snap.shutterSeconds
                    // Publishing re-evaluates the whole camera screen: skip readings that look the same.
                    if !next.showsSameExposure(as: self.telemetry) {
                        self.telemetry = next
                    }
                }
            }
        }
    }

    /// Stops the readouts and frees the shutter: a stopped session may never deliver the photo in flight.
    private func suspendLiveState() {
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        if isCapturing {
            isCapturing = false
        }
    }

    // MARK: - Interruptions & Errors

    /// iOS takes the camera away for calls, the lock screen, or thermal pressure, and posts these on any queue.
    private func observeSession() {
        let observers: [(Notification.Name, Selector)] = [
            (AVCaptureSession.wasInterruptedNotification, #selector(sessionWasInterrupted)),
            (AVCaptureSession.interruptionEndedNotification, #selector(sessionInterruptionEnded)),
            (AVCaptureSession.runtimeErrorNotification, #selector(sessionRuntimeError)),
        ]
        for (name, selector) in observers {
            NotificationCenter.default.addObserver(self, selector: selector, name: name, object: controller.session)
        }
    }

    @objc nonisolated private func sessionWasInterrupted(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.suspendLiveState()
        }
    }

    @objc nonisolated private func sessionInterruptionEnded(_ notification: Notification) {
        resumeSession()
    }

    @objc nonisolated private func sessionRuntimeError(_ notification: Notification) {
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
        Task { @MainActor [weak self] in
            self?.suspendLiveState()
        }
        resumeSession(afterError: error?.localizedDescription ?? "The camera stopped unexpectedly.")
    }

    /// Restarts the session unless it was stopped on purpose. After an error, only as often as the
    /// `RestartLimiter` allows; beyond that the error is shown instead.
    nonisolated private func resumeSession(afterError errorMessage: String? = nil) {
        let ctrl = controller
        ctrl.sessionQueue.async { [weak self] in
            guard ctrl.shouldBeRunning else { return }
            var failure: String?
            if !ctrl.session.isRunning {
                if errorMessage == nil || ctrl.restartLimiter.allowRestart(at: .now) {
                    ctrl.session.startRunning()
                } else {
                    failure = errorMessage
                }
            }
            let finalFailure = failure
            Task { @MainActor [weak self] in
                if let finalFailure {
                    self?.lastErrorMessage = finalFailure
                } else {
                    self?.startTelemetryPolling()
                }
            }
        }
    }

    // MARK: - Status Banner

    /// Replaces the banner and any pending dismissal, so an older timer never clears a newer message.
    private func showBanner(_ message: String?, dismissAfter delay: Duration? = nil) {
        bannerTask?.cancel()
        bannerTask = nil
        statusBanner = message
        guard let delay else { return }
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }
}

// MARK: - Live Video Delegate (Feeds Metal EDR Viewfinder)

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let is10Bit =
            fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isFront = (connection.inputPorts.first?.sourceDevicePosition == .front)
        frameBox.update(pixelBuffer: pixelBuffer, isHLG10Bit: is10Bit, isFrontCamera: isFront)
    }
}

// MARK: - Photo Capture Delegate (RAW -> Prism -> Gamma 2.2 + ISO Gain Map -> Photos)

extension CameraManager: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        let fileData = photo.fileDataRepresentation()
        let isRAW = photo.isRawPhoto
        let errorMessage = error?.localizedDescription

        Task(priority: .userInitiated) { @MainActor [weak self] in
            guard let self else { return }
            self.isCapturing = false

            if let errorMessage {
                self.lastErrorMessage = errorMessage
                return
            }

            guard let fileData else {
                self.lastErrorMessage = "Captured photo contained no data."
                return
            }

            let settings = self.pendingCaptureSettings ?? PrismSettings.loadSaved()
            let range = settings.defaultCaptureRange
            self.isProcessing = true
            self.showBanner(isRAW ? "Developing RAW through Prism…" : "Processing through Prism…")

            do {
                let saved = try await Self.developAndSave(
                    fileData: fileData,
                    isRAW: isRAW,
                    settings: settings,
                    range: range,
                    processor: self.rawProcessor,
                    exporter: self.photoExporter
                )
                self.isProcessing = false
                self.showBanner(
                    "Saved \(saved.metrics.exportSummary(for: range, settings: settings))",
                    dismissAfter: .seconds(2.6)
                )
                if let record = saved.record {
                    self.onCaptureCompleted?(record)
                }
            } catch {
                self.isProcessing = false
                self.showBanner(nil)
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    /// Renders, exports, and archives a capture off the main actor. Returns only the record and metrics, so
    /// every full-resolution texture and encoded buffer is released as soon as the photo is saved.
    @concurrent
    nonisolated private static func developAndSave(
        fileData: Data,
        isRAW: Bool,
        settings: PrismSettings,
        range: ExportDynamicRange,
        processor: RAWProcessor,
        exporter: PhotoExporter
    ) async throws -> (record: CapturedPhotoRecord?, metrics: HDRFrameMetrics) {
        let processed =
            isRAW
            ? try processor.processRAWForExport(dngData: fileData, settings: settings, range: range)
            : try processor.processImageForExport(imageData: fileData, settings: settings, range: range)
        let rawData = isRAW ? fileData : nil
        let exportedBytes = try await exporter.exportToPhotos(
            result: processed,
            rawDNGData: rawData,
            settings: settings,
            range: range
        )
        let record = GalleryStore.shared.saveCapture(
            rawDNGData: rawData,
            exportedData: exportedBytes,
            fileFormat: settings.exportFileFormat(for: range),
            settings: settings,
            metrics: processed.hdrMetrics
        )
        return (record, processed.hdrMetrics)
    }
}
