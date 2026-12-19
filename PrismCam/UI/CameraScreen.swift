import AVFoundation
import SwiftUI

struct CameraScreen: View {
    @StateObject private var camera = CameraManager()
    @State private var settings: PrismSettings = PrismSettings.loadSaved()
    @State private var resolvedMatrices: PrismResolvedMatrices = PrismPrimaryAuthoring.resolve(.prismDefault)
    @State private var resolveTask: Task<Void, Never>?
    /// Pending debounced settings save. Nil when everything is stored.
    @State private var saveTask: Task<Void, Never>?
    @State private var thumbnailTask: Task<Void, Never>?
    @State private var reloadTask: Task<Void, Never>?
    /// True while `CameraScreen` itself is on screen (between `onAppear` / `onDisappear`).
    @State private var isScreenVisible = false

    /// True while the Prism dock replaces the shutter deck below the live viewfinder.
    @State private var isEditingPrism = false
    @State private var showExportSettings = false
    @State private var showResetAllConfirmation = false
    @State private var showGallery = false
    @AppStorage("com.prismcam.showGrid") private var showGrid = true
    @State private var showHDRHighlights = false
    @State private var previewMode: PreviewDisplayMode = .hdr
    @State private var splitPosition: Float = 0.5

    @State private var focusReticlePoint: CGPoint?
    /// True while the reticle marks an AE/AF lock and therefore stays on screen.
    @State private var isReticlePinned = false
    @State private var reticleTask: Task<Void, Never>?
    @State private var isShutterBlinking = false
    @State private var shutterBlinkTask: Task<Void, Never>?

    @State private var recentRecords: [CapturedPhotoRecord] = []
    @State private var latestThumbnail: UIImage?
    @State private var latestThumbnailID: UUID?
    /// A just-finished capture whose thumbnail should bounce in when it appears.
    @State private var bouncingCaptureID: UUID?
    @State private var thumbnailBounceCount = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.authorizationDenied {
                permissionDeniedView
            } else {
                cameraInterface
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            isScreenVisible = true
            camera.onCaptureCompleted = { record in
                // `onChange(of: recentRecords)` swaps the thumbnail.
                bouncingCaptureID = record.id
                recentRecords.insertNewestFirst(record)
                // Saving may have pruned the oldest capture from disk.
                reloadRecords()
            }
            refreshLatestThumbnail()
            reloadRecords()
            scheduleResolve(settings.flight)
            if !showGallery {
                camera.start(captureMode: settings.captureMode)
            }
        }
        .onDisappear {
            isScreenVisible = false
            flushPendingSave()
            resolveTask?.cancel()
            thumbnailTask?.cancel()
            reloadTask?.cancel()
            camera.stop()
        }
        .onChange(of: settings) { oldValue, newValue in
            scheduleSave()
            if oldValue.flight != newValue.flight {
                scheduleResolve(newValue.flight)
            }
            // Only real changes: a ruler drag must not queue work behind the capture session.
            if oldValue.captureMode != newValue.captureMode {
                camera.updateCaptureMode(newValue.captureMode)
            }
        }
        .onChange(of: isEditingPrism) { _, isEditing in
            if !isEditing {
                flushPendingSave()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // The app may be terminated without further notice once it leaves the foreground.
            if phase != .active {
                flushPendingSave()
            }
            // iOS takes the camera away in the background, so release it cleanly and start again on return.
            if phase == .background {
                camera.stop()
            } else if phase == .active {
                resumeCameraIfVisible()
            }
        }
        // `.fullScreenCover` does not fire `onDisappear` on the presenter, so pause the 60fps
        // capture session + Metal viewfinder explicitly while the Gallery / RAW Lab is up.
        .onChange(of: showGallery) { _, isShowing in
            if isShowing {
                // Let an in-flight shutter press finish; `onChange(of: camera.isCapturing)` stops afterwards.
                if !camera.isCapturing {
                    camera.stop()
                }
            } else {
                resumeCameraIfVisible()
            }
        }
        .onChange(of: camera.isCapturing) { _, capturing in
            if !capturing && showGallery {
                camera.stop()
            }
        }
        .sheet(isPresented: $showExportSettings) {
            ExportOptionsSheet(settings: $settings)
        }
        .onChange(of: previewMode) { _, newMode in
            if newMode == .sdr {
                showHDRHighlights = false
            }
        }
        .onChange(of: recentRecords) { _, _ in
            refreshLatestThumbnail()
        }
        .onChange(of: camera.isAEAFLocked) { _, isLocked in
            // Unlocked by the pill or a lens switch (a tap elsewhere has already moved the reticle).
            if !isLocked && isReticlePinned {
                hideFocusReticle()
            }
        }
        .fullScreenCover(isPresented: $showGallery, onDismiss: reloadRecords) {
            // Straight to the last photo taken, with the grid behind its Back button.
            GalleryView(
                records: $recentRecords,
                defaultSettings: settings,
                initialRecordID: recentRecords.newest?.id
            )
        }
        .alert("Camera Notice", isPresented: isShowingError) {
            Button("OK", role: .cancel) { camera.lastErrorMessage = nil }
        } message: {
            Text(camera.lastErrorMessage ?? "")
        }
    }

    private var isShowingError: Binding<Bool> {
        Binding(
            get: { camera.lastErrorMessage != nil },
            set: { if !$0 { camera.lastErrorMessage = nil } }
        )
    }

    // MARK: - Main Camera Layout

    private var cameraInterface: some View {
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 14)
                .padding(.vertical, 2)

            // Live 4:3 EDR Metal Prism Viewfinder
            GeometryReader { geo in
                ZStack {
                    EDRViewfinderView(
                        frameBox: camera.frameBox,
                        settings: settings,
                        resolvedMatrices: resolvedMatrices,
                        splitPosition: (effectiveMode == .split) ? splitPosition : 0.0,
                        showHDRHighlights: (effectiveMode != .sdr) && showHDRHighlights,
                        previewSDRMode: (effectiveMode == .sdr),
                        isPaused: showGallery || scenePhase != .active,
                        onTapToFocus: { pointOfInterest, location in
                            camera.focusAndExpose(atNormalizedPoint: pointOfInterest)
                            showFocusReticle(at: location, pinned: false)
                        },
                        onLongPressToLock: { pointOfInterest, location in
                            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                            camera.focusAndExpose(atNormalizedPoint: pointOfInterest, lock: true)
                            showFocusReticle(at: location, pinned: true)
                        }
                    )

                    if showGrid {
                        ruleOfThirdsGrid
                            .allowsHitTesting(false)
                    }

                    if let pt = focusReticlePoint {
                        focusReticle
                            .position(pt)
                            .allowsHitTesting(false)
                    }

                    // Shutter blink: the preview goes black for a moment as the frame is taken.
                    Color.black
                        .opacity(isShutterBlinking ? 1 : 0)
                        .allowsHitTesting(false)

                    if effectiveMode == .split {
                        splitSliderOverlay(width: geo.size.width)
                    }

                    // AE/AF lock + status toast (developing / saved metrics) on top, lenses at the bottom
                    VStack(spacing: 8) {
                        if camera.isAEAFLocked {
                            aeafLockPill
                                .transition(.opacity)
                        }
                        if let banner = camera.statusBanner {
                            Text(banner)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .allowsHitTesting(false)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        Spacer()
                        if effectiveMode != .sdr && showHDRHighlights {
                            Text("HDR Highlight Map")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.pink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.65), in: Capsule())
                                .allowsHitTesting(false)
                        }
                        if camera.availableLenses.count > 1 {
                            lensSwitcher
                        }
                    }
                    .padding(.vertical, 10)
                    .animation(.easeInOut(duration: 0.2), value: camera.statusBanner)
                    .animation(.easeInOut(duration: 0.2), value: camera.isAEAFLocked)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            // Match the 4:3 sensor frame so overlays and focus points line up with the image itself.
            .aspectRatio(3.0 / 4.0, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 4)

            // Both states share one fixed height, so the viewfinder never resizes or moves.
            ZStack {
                if isEditingPrism {
                    PhotosStyleEditorDock(settings: $settings, resolvedMatrices: resolvedMatrices)
                        .transition(.opacity)
                } else {
                    bottomControlDeck
                        .transition(.opacity)
                }
            }
            .frame(height: PhotosStyleEditorDock.height)
        }
    }

    private func setEditingPrism(_ isEditing: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            isEditingPrism = isEditing
        }
    }

    // MARK: - Top Bar

    /// The camera's quick controls, or just what Prism editing needs. Both have the same height.
    private var topBar: some View {
        HStack(spacing: 6) {
            if !isEditingPrism {
                flashButton
                captureSourceMenu
            }
            hdrSDRButton
            Spacer(minLength: 0)
            CameraMoreMenu(
                settings: $settings,
                previewMode: $previewMode,
                showGrid: $showGrid,
                showHDRHighlights: $showHDRHighlights,
                showExportSettings: $showExportSettings,
                showResetAllConfirmation: $showResetAllConfirmation
            )
            if isEditingPrism {
                Button {
                    setEditingPrism(false)
                } label: {
                    Text("Done")
                        .foregroundStyle(.black)
                        .topBarPill(fill: .yellow)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var flashButton: some View {
        Button {
            camera.cycleFlashMode()
        } label: {
            Image(systemName: flashIconName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(camera.flashMode == .off ? .white : .yellow)
                .topBarCircle()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Flash")
        .accessibilityValue(flashModeName)
    }

    /// Shows the format actually in use, which can differ from the choice if unsupported.
    private var captureSourceMenu: some View {
        Menu {
            Picker("Capture Source", selection: $settings.captureMode) {
                ForEach(RAWCaptureMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(camera.telemetry.isRAWActive ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text(camera.telemetry.rawFormatLabel)
            }
            .foregroundStyle(.white)
            .topBarPill()
        }
        .accessibilityLabel("Capture source")
        .accessibilityValue(camera.telemetry.rawFormatLabel)
    }

    /// Quick HDR / SDR check; the full set of preview modes is in the menu.
    private var hdrSDRButton: some View {
        Button {
            previewMode = (previewMode == .sdr) ? .hdr : .sdr
        } label: {
            Text(
                effectiveMode == .sdr
                    ? "SDR \(settings.sdrTransferFunction.shortLabel)"
                    : String(format: "HDR +%.2f EV", settings.hdrPeakStops)
            )
            .foregroundStyle(effectiveMode == .sdr ? .white : .yellow)
            .topBarPill()
        }
        .buttonStyle(.plain)
        .disabled(isSDROnly)
        .accessibilityLabel(effectiveMode == .sdr ? "SDR preview" : "HDR preview")
    }

    private var flashModeName: String {
        switch camera.flashMode {
        case .auto: return "Auto"
        case .on: return "On"
        default: return "Off"
        }
    }

    private var flashIconName: String {
        switch camera.flashMode {
        case .off: return "bolt.slash"
        case .auto: return "bolt.badge.automatic"
        case .on: return "bolt.fill"
        @unknown default: return "bolt.slash"
        }
    }

    // MARK: - Preview Mode

    private var effectiveMode: PreviewDisplayMode {
        previewMode.effective(for: settings)
    }

    private var isSDROnly: Bool {
        PreviewDisplayMode.isSDROnly(settings)
    }

    // MARK: - Captures

    /// Re-reads the saved captures off the main thread. `onChange(of: recentRecords)` then refreshes
    /// the thumbnail if anything differs.
    private func reloadRecords() {
        reloadTask?.cancel()
        reloadTask = Task {
            while !Task.isCancelled {
                let before = recentRecords
                let loaded = await Task.detached(priority: .userInitiated) {
                    GalleryStore.shared.loadRecords()
                }.value
                guard !Task.isCancelled else { return }
                // A capture or delete landed while reading: the snapshot may predate it, so read again.
                guard recentRecords == before else { continue }
                recentRecords = loaded
                return
            }
        }
    }

    /// Shows the newest capture's thumbnail without touching disk on the main thread.
    private func refreshLatestThumbnail() {
        thumbnailTask?.cancel()
        guard let newest = recentRecords.newest else {
            latestThumbnail = nil
            latestThumbnailID = nil
            return
        }
        if let cached = GalleryStore.shared.cachedThumbnail(for: newest) {
            showThumbnail(cached, for: newest)
            return
        }
        thumbnailTask = Task {
            let image = await GalleryStore.shared.loadThumbnail(for: newest)
            guard !Task.isCancelled else { return }
            showThumbnail(image, for: newest)
        }
    }

    private func showThumbnail(_ image: UIImage?, for record: CapturedPhotoRecord) {
        withAnimation(.easeOut(duration: 0.2)) {
            latestThumbnail = image
            latestThumbnailID = record.id
        }
        if bouncingCaptureID == record.id {
            bouncingCaptureID = nil
            if !reduceMotion {
                thumbnailBounceCount += 1
            }
        }
    }

    // MARK: - Session & Matrices

    /// Restarts capture after the Gallery closes or the app returns, only if the camera screen is actually
    /// visible.
    /// `start` is idempotent (the session queue skips `startRunning` when already running).
    private func resumeCameraIfVisible() {
        guard isScreenVisible, !showGallery, scenePhase == .active, !camera.authorizationDenied else { return }
        camera.start(captureMode: settings.captureMode)
    }

    /// Applies cached / default Prism matrices immediately; runs the Oklab LM solver off the main
    /// thread on a cache miss. Solves are serialized so dragging a Flight slider never piles up work.
    private func scheduleResolve(_ flight: PrismFlightSettings) {
        let previous = resolveTask
        previous?.cancel()
        if let cached = PrismPrimaryAuthoring.cachedResolve(flight) {
            resolvedMatrices = cached
            resolveTask = nil
            return
        }
        resolveTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            let resolved = await PrismPrimaryAuthoring.resolveInBackground(flight)
            guard !Task.isCancelled else { return }
            resolvedMatrices = resolved
        }
    }

    // MARK: - Saving Settings

    /// Stores the settings once they stop changing, so dragging a ruler never encodes JSON on every step.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            flushPendingSave()
        }
    }

    private func flushPendingSave() {
        guard let pending = saveTask else { return }
        pending.cancel()
        saveTask = nil
        settings.save()
    }

    // MARK: - Bottom Control Deck

    private var hasExposureBias: Bool {
        abs(camera.exposureBiasEV) > 0.05
    }

    private var bottomControlDeck: some View {
        VStack(spacing: 18) {
            // Live exposure readout
            HStack(spacing: 14) {
                Text("ISO \(Int(camera.telemetry.iso))")
                Text(camera.telemetry.shutterDisplay)
                if camera.telemetry.is10BitPreview {
                    Text("10-bit HLG")
                }
                Text("SDR \(settings.sdrTransferFunction.shortLabel)")
            }
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.7))

            // Exposure compensation (great for RAW ETTR); the value resets to 0 when tapped
            HStack(spacing: 10) {
                Text("EV")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    // Same width as the value, so the slider's center lines up with the shutter.
                    .frame(width: 40, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { Double(camera.exposureBiasEV) },
                        set: { camera.setExposureBias(Float(($0 * 10).rounded() / 10)) }
                    ),
                    in: -3.0...3.0,
                    neutralValue: 0
                ) {
                    Text("Exposure compensation")
                }
                .accessibilityValue(String(format: "%+.1f EV", camera.exposureBiasEV))
                Button {
                    camera.setExposureBias(0)
                } label: {
                    Text(hasExposureBias ? String(format: "%+.1f", camera.exposureBiasEV) : "0.0")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(hasExposureBias ? .yellow : .white.opacity(0.7))
                        .frame(width: 40, height: 30, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasExposureBias)
                .accessibilityLabel("Reset exposure compensation")
            }
            .padding(.horizontal, 28)

            // Primary Shutter Bar
            HStack {
                // Gallery / Recent Capture Thumbnail
                Button {
                    showGallery = true
                } label: {
                    ZStack {
                        if let thumb = latestThumbnail, let thumbID = latestThumbnailID {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Color.white.opacity(0.35), lineWidth: 1)
                                )
                                // New identity per photo, so a new capture cross-fades over the last one.
                                .id(thumbID)
                                .transition(.opacity)
                        } else {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.white.opacity(0.1))
                                .frame(width: 52, height: 52)
                                .overlay(
                                    Image(systemName: "photo.on.rectangle")
                                        .foregroundStyle(.white.opacity(0.6))
                                )
                        }
                    }
                    .phaseAnimator([1.0, 1.1], trigger: thumbnailBounceCount) { content, scale in
                        content.scaleEffect(scale)
                    } animation: { scale in
                        scale > 1 ? .easeOut(duration: 0.12) : .spring(duration: 0.3, bounce: 0.4)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(recentRecords.isEmpty ? "Gallery" : "Last photo")

                Spacer()

                // Shutter Button
                Button {
                    let haptic = UIImpactFeedbackGenerator(style: .medium)
                    haptic.impactOccurred()
                    blinkShutter()
                    camera.capturePhoto(settings: settings)
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white, lineWidth: 4)
                            .frame(width: 74, height: 74)
                        Circle()
                            .fill(Color.white)
                            .frame(width: camera.isCapturing ? 56 : 62, height: camera.isCapturing ? 56 : 62)
                            .animation(.easeOut(duration: 0.12), value: camera.isCapturing)
                        if camera.isProcessing {
                            ProgressView()
                                .tint(.black)
                        }
                    }
                }
                // Ignores taps during a capture without the gray tint `disabled` would add.
                .allowsHitTesting(!camera.isCapturing)
                .buttonStyle(.plain)
                .accessibilityLabel("Take photo")

                Spacer()

                // Swaps this deck for the Prism dock
                Button {
                    setEditingPrism(true)
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 20, weight: .semibold))
                        Text("Prism")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        if settings.hasVisualEdits {
                            Circle()
                                .fill(Color.yellow)
                                .frame(width: 7, height: 7)
                                .padding(5)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Prism")
                .accessibilityValue(settings.hasVisualEdits ? "Modified" : "Default")
            }
            .padding(.horizontal, 28)
        }
        // The deck has a fixed height: the largest text sizes would spill over the viewfinder.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    // MARK: - Overlays

    private var ruleOfThirdsGrid: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width
                let h = geo.size.height
                path.move(to: CGPoint(x: w / 3, y: 0))
                path.addLine(to: CGPoint(x: w / 3, y: h))
                path.move(to: CGPoint(x: 2 * w / 3, y: 0))
                path.addLine(to: CGPoint(x: 2 * w / 3, y: h))
                path.move(to: CGPoint(x: 0, y: h / 3))
                path.addLine(to: CGPoint(x: w, y: h / 3))
                path.move(to: CGPoint(x: 0, y: 2 * h / 3))
                path.addLine(to: CGPoint(x: w, y: 2 * h / 3))
            }
            .stroke(Color.white.opacity(0.22), lineWidth: 0.6)
        }
    }

    private var focusReticle: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(Color.yellow, lineWidth: 1.5)
            .frame(width: 68, height: 68)
            .transition(.scale(scale: 1.25).combined(with: .opacity))
    }

    /// Yellow lock badge, as in the Camera app. Tapping it returns to continuous AE/AF.
    private var aeafLockPill: some View {
        Button {
            camera.unlockAEAF()
        } label: {
            Text("AE/AF LOCK")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.yellow, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle().inset(by: -10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Focus and exposure locked")
        .accessibilityHint("Unlocks focus and exposure.")
    }

    /// Lens pills floating over the bottom of the viewfinder.
    private var lensSwitcher: some View {
        HStack(spacing: 0) {
            ForEach(camera.availableLenses) { lens in
                let isActive = camera.activeLens == lens
                Button {
                    camera.switchLens(to: lens)
                } label: {
                    Text(lens.pillLabel(isActive: isActive))
                        .font(.system(size: isActive ? 14 : 12, weight: .bold).monospacedDigit())
                        .foregroundStyle(isActive ? .yellow : .white)
                        .frame(width: isActive ? 38 : 30, height: isActive ? 38 : 30)
                        .background(Color.black.opacity(isActive ? 0.55 : 0.35), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(lens.rawValue) lens")
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
        .padding(.horizontal, 2)
        .background(.ultraThinMaterial, in: Capsule())
        .animation(.snappy(duration: 0.2), value: camera.activeLens)
    }

    private func splitSliderOverlay(width: CGFloat) -> some View {
        ZStack(alignment: .top) {
            HStack {
                Text("SDR")
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.6), in: Capsule())
                Spacer()
                Text(String(format: "HDR +%.2f", settings.hdrPeakStops))
                    .font(.caption2.bold())
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.6), in: Capsule())
            }
            .padding(10)
            .allowsHitTesting(false)

            // Drag handle
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let pos = Float(value.location.x / max(1, width))
                            splitPosition = max(0.05, min(0.95, pos))
                        }
                )
        }
    }

    // MARK: - Focus & Shutter Feedback

    /// Marks the focus point: briefly for a tap, or until unlocked when `pinned` by an AE/AF lock.
    private func showFocusReticle(at point: CGPoint, pinned: Bool) {
        reticleTask?.cancel()
        isReticlePinned = pinned
        withAnimation(.easeOut(duration: 0.15)) {
            focusReticlePoint = point
        }
        guard !pinned else { return }
        reticleTask = Task {
            try? await Task.sleep(for: .seconds(1.1))
            guard !Task.isCancelled else { return }
            hideFocusReticle()
        }
    }

    private func hideFocusReticle() {
        reticleTask?.cancel()
        isReticlePinned = false
        withAnimation(.easeOut(duration: 0.25)) {
            focusReticlePoint = nil
        }
    }

    /// ~100 ms black flash over the preview confirming the shot.
    private func blinkShutter() {
        shutterBlinkTask?.cancel()
        isShutterBlinking = true
        shutterBlinkTask = Task {
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.05)) {
                isShutterBlinking = false
            }
        }
    }

    // MARK: - Permission

    private var permissionDeniedView: some View {
        ContentUnavailableView {
            Label("Camera Access Required", systemImage: "camera.fill")
        } description: {
            Text("PrismCam uses the camera to capture RAW photos and preview them live through Prism.")
        } actions: {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(.black)
        }
    }
}

// MARK: - More Menu

/// View options, export settings, and resets. A separate view that depends only on bindings, so the
/// camera's frequent exposure updates never rebuild the menu while it is open.
private struct CameraMoreMenu: View {
    @Binding var settings: PrismSettings
    @Binding var previewMode: PreviewDisplayMode
    @Binding var showGrid: Bool
    @Binding var showHDRHighlights: Bool
    @Binding var showExportSettings: Bool
    @Binding var showResetAllConfirmation: Bool

    private var effectiveMode: PreviewDisplayMode {
        previewMode.effective(for: settings)
    }

    /// Shows the effective mode (SDR when settings carry no HDR headroom) while storing the user's choice.
    private var previewModeBinding: Binding<PreviewDisplayMode> {
        Binding(
            get: { effectiveMode },
            set: { previewMode = $0 }
        )
    }

    private var isHighlighted: Bool {
        effectiveMode == .split || (effectiveMode != .sdr && showHDRHighlights)
    }

    var body: some View {
        Menu {
            Picker("Preview", selection: previewModeBinding) {
                ForEach(PreviewDisplayMode.allCases) { mode in
                    Text(mode.menuTitle).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .disabled(PreviewDisplayMode.isSDROnly(settings))

            Section("Overlays") {
                Toggle("Grid", isOn: $showGrid)
                Toggle("HDR Highlight Map", isOn: $showHDRHighlights)
                    .disabled(effectiveMode == .sdr)
            }

            Section {
                Button {
                    showExportSettings = true
                } label: {
                    Label("Export Settings…", systemImage: "gearshape")
                }

                Menu {
                    Button("Prism Recommended") { settings.resetVisualEdits(to: .prismRecommended) }
                    Button("Neutral Grade") { settings.resetVisualEdits(to: .prismNeutralGrade) }
                    Button("Reset All Settings…", role: .destructive) { showResetAllConfirmation = true }
                        .disabled(settings == .prismRecommended)
                } label: {
                    Label("Reset Settings", systemImage: "arrow.counterclockwise")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isHighlighted ? .yellow : .white)
                .topBarCircle()
        }
        .tint(.white)
        .accessibilityLabel("More")
        .confirmationDialog(
            "Reset all Prism, RAW, and export settings?",
            isPresented: $showResetAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset All Settings", role: .destructive) { settings = .prismRecommended }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - Top Bar Styling

extension View {
    /// 34 pt round control with a 44 pt touch target.
    fileprivate func topBarCircle() -> some View {
        frame(width: 34, height: 34)
            .background(Color.white.opacity(0.12), in: Circle())
            .frame(height: 44)
            .contentShape(Rectangle().inset(by: -5))
    }

    /// Compact text pill with a 44 pt tall touch target.
    fileprivate func topBarPill(fill: Color = .white.opacity(0.12)) -> some View {
        font(.footnote.weight(.semibold).monospacedDigit())
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(fill, in: Capsule())
            .frame(height: 44)
            .contentShape(Rectangle())
    }
}
