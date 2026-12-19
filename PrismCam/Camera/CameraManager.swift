@preconcurrency import AVFoundation
import Combine
import CoreImage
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
}

// MARK: - Live Frame Handoff

/// Thread-safe holder for the latest live camera CVPixelBuffer (zero-allocation frame handoff to Metal).
final class LiveFrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var isHLG10Bit: Bool = false
    private var isFrontCamera: Bool = false

    func update(pixelBuffer: CVPixelBuffer, isHLG10Bit: Bool, isFrontCamera: Bool) {
        lock.lock()
        self.buffer = pixelBuffer
        self.isHLG10Bit = isHLG10Bit
        self.isFrontCamera = isFrontCamera
        lock.unlock()
    }

    func latest() -> (buffer: CVPixelBuffer, isHLG10Bit: Bool, isFrontCamera: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard let buf = buffer else { return nil }
        return (buf, isHLG10Bit, isFrontCamera)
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

        // Configure 10-bit HLG HDR live preview if supported by active photo format; else BGRA
        var using10Bit = false
        if device.activeFormat.isVideoHDRSupported,
            videoOutput.availableVideoPixelFormatTypes.contains(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        {
            do {
                try device.lockForConfiguration()
                device.automaticallyAdjustsVideoHDREnabled = false
                device.isVideoHDREnabled = true
                device.unlockForConfiguration()
                videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                ]
                using10Bit = true
            } catch {
                videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
            }
        } else {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
        }
        isCurrentPreview10Bit = using10Bit

        if let conn = videoOutput.connection(with: .video), conn.isVideoRotationAngleSupported(90) {
            conn.videoRotationAngle = 90
        }
        if let photoConn = photoOutput.connection(with: .video), photoConn.isVideoRotationAngleSupported(90) {
            photoConn.videoRotationAngle = 90
        }

        // Keep ProRAW enabled alongside Bayer RAW when supported so switching capture modes
        // requires zero mid-capture pipeline reconfiguration.
        if photoOutput.isAppleProRAWSupported {
            photoOutput.isAppleProRAWEnabled = true
        }

        session.commitConfiguration()
        let status = configurePhotoOutput()
        return (errorMsg, status)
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

    private let rawProcessor = RAWProcessor()
    private let photoExporter = PhotoExporter()

    // MARK: - Session Lifecycle

    func start(captureMode: RAWCaptureMode) {
        let ctrl = controller
        ctrl.sessionQueue.async {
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
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        let ctrl = controller
        ctrl.sessionQueue.async {
            if ctrl.session.isRunning {
                ctrl.session.stopRunning()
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
        let videoDelegate: AVCaptureVideoDataOutputSampleBufferDelegate = self

        ctrl.sessionQueue.async { [weak self] in
            var discoveredLenses: [CameraLens]?
            var initialStatus: (isRAW: Bool, label: String, is10Bit: Bool)?
            var initialError: String?

            if !ctrl.isConfigured {
                discoveredLenses = ctrl.discoverAvailableLenses()
                ctrl.session.beginConfiguration()
                ctrl.session.sessionPreset = .photo

                if ctrl.session.canAddOutput(ctrl.photoOutput) {
                    ctrl.session.addOutput(ctrl.photoOutput)
                    ctrl.photoOutput.maxPhotoQualityPrioritization = .quality
                }

                ctrl.videoOutput.alwaysDiscardsLateVideoFrames = true
                ctrl.videoOutput.setSampleBufferDelegate(videoDelegate, queue: ctrl.videoQueue)
                if ctrl.session.canAddOutput(ctrl.videoOutput) {
                    ctrl.session.addOutput(ctrl.videoOutput)
                }

                ctrl.session.commitConfiguration()
                let attachResult = ctrl.attachLens(.wide)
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
        telemetry.isRAWActive = status.isRAW
        telemetry.rawFormatLabel = status.label
        telemetry.is10BitPreview = status.is10Bit
    }

    private func startTelemetryPolling() {
        telemetryTimer?.invalidate()
        let ctrl = controller
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard self != nil else { return }
            ctrl.sessionQueue.async { [weak self] in
                guard let snap = ctrl.readExposureSnapshot() else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.telemetry.iso = snap.iso
                    self.telemetry.shutterSeconds = snap.shutterSeconds
                }
            }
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

        Task { @MainActor [weak self] in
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
            self.isProcessing = true
            self.statusBanner = isRAW ? "Developing RAW through Prism…" : "Processing through Prism…"

            let processor = self.rawProcessor
            let exporter = self.photoExporter

            Task.detached(priority: .userInitiated) {
                do {
                    let processed: ProcessedRAWResult
                    let rawDataForArchive: Data?

                    if isRAW {
                        processed = try processor.processRAWForExport(dngData: fileData, settings: settings)
                        rawDataForArchive = fileData
                    } else {
                        guard let ci = CIImage(data: fileData, options: [.applyOrientationProperty: true]) else {
                            throw RAWProcessor.ProcessingError.invalidRAWData
                        }
                        let extent = ci.extent.integral
                        let normalized = ci.transformed(
                            by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)
                        )
                        let engine = PrismMetalEngine.shared
                        let tex = try engine.makeFloatTexture(
                            width: Int(extent.width),
                            height: Int(extent.height),
                            pixelFormat: .rgba32Float
                        )
                        if let cb = engine.commandQueue.makeCommandBuffer() {
                            engine.ciContext.render(
                                normalized,
                                to: tex,
                                commandBuffer: cb,
                                bounds: CGRect(origin: .zero, size: extent.size),
                                colorSpace: ColorSpaceFactory.extendedLinearBT709
                            )
                            cb.commit()
                            await cb.completed()
                        }
                        processed = try processor.runDualPrismPasses(
                            linearTexture: tex,
                            metadata: ci.properties,
                            settings: settings
                        )
                        rawDataForArchive = nil
                    }

                    let exportedBytes = try await exporter.exportToPhotos(
                        result: processed,
                        rawDNGData: rawDataForArchive,
                        settings: settings
                    )

                    let record = GalleryStore.shared.saveCapture(
                        rawDNGData: rawDataForArchive,
                        exportedData: exportedBytes,
                        settings: settings,
                        metrics: processed.hdrMetrics
                    )

                    await MainActor.run {
                        self.isProcessing = false
                        if settings.exportFormat.includesHDRGainMap && settings.hdrPeakStops > 0.05 {
                            self.statusBanner = String(
                                format: "Saved HDR (+%.2f EV · %.1f%% HDR) + γ2.2 SDR",
                                processed.hdrMetrics.peakStopsAboveSDR,
                                processed.hdrMetrics.percentPixelsInHDR
                            )
                        } else {
                            self.statusBanner = "Saved γ2.2 SDR photo"
                        }
                        if let record {
                            self.onCaptureCompleted?(record)
                        }
                    }

                    try? await Task.sleep(nanoseconds: 2_600_000_000)
                    await MainActor.run {
                        if !self.isProcessing {
                            self.statusBanner = nil
                        }
                    }
                } catch {
                    await MainActor.run {
                        self.isProcessing = false
                        self.statusBanner = nil
                        self.lastErrorMessage = error.localizedDescription
                    }
                }
            }
        }
    }
}
