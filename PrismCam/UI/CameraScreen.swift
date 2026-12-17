import AVFoundation
import SwiftUI

public struct CameraScreen: View {
    @StateObject private var camera = CameraManager()
    @State private var settings: PrismSettings = PrismSettings.loadSaved()
    @State private var resolvedMatrices: PrismResolvedMatrices = PrismPrimaryAuthoring.resolve(PrismSettings.loadSaved().flight)

    @State private var showPrismSheet = false
    @State private var showDevelopLab = false
    @State private var showGrid = true
    @State private var showHDRHighlights = false
    @State private var previewSDRMode = false
    @State private var splitEnabled = false
    @State private var splitPosition: Float = 0.5

    @State private var focusReticlePoint: CGPoint?
    @State private var recentRecords: [CapturedPhotoRecord] = GalleryStore.shared.loadRecords()
    @State private var latestThumbnail: UIImage?

    public init() {}

    public var body: some View {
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
            camera.onCaptureCompleted = { record in
                recentRecords.insert(record, at: 0)
                latestThumbnail = GalleryStore.shared.thumbnailImage(for: record)
            }
            if let first = recentRecords.first {
                latestThumbnail = GalleryStore.shared.thumbnailImage(for: first)
            }
            camera.start(captureMode: settings.captureMode)
        }
        .onDisappear {
            camera.stop()
        }
        .onChange(of: settings) { _, newValue in
            newValue.save()
            resolvedMatrices = PrismPrimaryAuthoring.resolve(newValue.flight)
            camera.updateCaptureMode(newValue.captureMode)
        }
        .sheet(isPresented: $showPrismSheet) {
            PrismControlsSheet(settings: $settings, resolvedMatrices: resolvedMatrices)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        .fullScreenCover(isPresented: $showDevelopLab) {
            DevelopView(
                records: $recentRecords,
                initialRecord: recentRecords.first,
                defaultSettings: settings
            )
        }
        .alert("Camera Notice", isPresented: Binding(
            get: { camera.lastErrorMessage != nil },
            set: { if !$0 { camera.lastErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { camera.lastErrorMessage = nil }
        } message: {
            Text(camera.lastErrorMessage ?? "")
        }
    }

    // MARK: - Main Camera Layout

    private var cameraInterface: some View {
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 8)

            // Live 4:3 EDR Metal Prism Viewfinder
            GeometryReader { geo in
                ZStack {
                    EDRViewfinderView(
                        frameBox: camera.frameBox,
                        settings: settings,
                        resolvedMatrices: resolvedMatrices,
                        splitPosition: splitEnabled ? splitPosition : 0.0,
                        showHDRHighlights: showHDRHighlights,
                        previewSDRMode: previewSDRMode,
                        onTapToFocus: { normalized in
                            camera.focusAndExpose(atNormalizedPoint: normalized)
                        }
                    )
                    .simultaneousGesture(
                        SpatialTapGesture()
                            .onEnded { value in
                                showFocusReticle(at: value.location)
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

                    if splitEnabled {
                        splitSliderOverlay(width: geo.size.width)
                    }

                    // Status toast pill (developing / saved metrics)
                    VStack {
                        if let banner = camera.statusBanner {
                            Text(banner)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(.top, 10)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        Spacer()
                        if showHDRHighlights {
                            Text("HDR >1.0 Highlight Overlay")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.pink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.65), in: Capsule())
                                .padding(.bottom, 8)
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: camera.statusBanner)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .padding(.horizontal, 4)

            bottomControlDeck
                .padding(.top, 10)
                .padding(.bottom, 12)
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 8) {
            // RAW capture mode badge
            Button {
                settings.captureMode = (settings.captureMode == .bayerRAW) ? .linearProRAW : .bayerRAW
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(camera.telemetry.isRAWActive ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(camera.telemetry.rawFormatLabel)
                        .font(.caption2.weight(.semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)

            // HDR Headroom / SDR Preview quick toggle
            Button {
                previewSDRMode.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: previewSDRMode ? "sun.min" : "sparkles")
                        .font(.caption2)
                    if previewSDRMode || !settings.exportFormat.includesHDRGainMap || settings.hdrPeakStops <= 0.05 {
                        Text("SDR γ2.2")
                            .font(.caption2.weight(.semibold))
                    } else {
                        Text(String(format: "HDR +%.2f EV", settings.hdrPeakStops))
                            .font(.caption2.weight(.semibold))
                    }
                }
                .foregroundStyle(previewSDRMode ? .white : .yellow)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer()

            // Split SDR | HDR compare toggle
            Button {
                splitEnabled.toggle()
            } label: {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(splitEnabled ? .yellow : .white.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(splitEnabled ? 0.2 : 0.08), in: Circle())
            }

            // HDR highlight overlay toggle
            Button {
                showHDRHighlights.toggle()
            } label: {
                Image(systemName: "sun.max.trianglebadge.exclamationmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(showHDRHighlights ? .pink : .white.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(showHDRHighlights ? 0.2 : 0.08), in: Circle())
            }

            // Grid toggle
            Button {
                showGrid.toggle()
            } label: {
                Image(systemName: "grid")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(showGrid ? .yellow : .white.opacity(0.7))
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.08), in: Circle())
            }

            // Flash cycle
            Button {
                camera.cycleFlashMode()
            } label: {
                Image(systemName: flashIconName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(camera.flashMode == .on ? .yellow : .white.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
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

    // MARK: - Bottom Control Deck

    private var bottomControlDeck: some View {
        VStack(spacing: 12) {
            // Telemetry readout
            HStack(spacing: 12) {
                Text("ISO \(Int(camera.telemetry.iso))")
                Text(camera.telemetry.shutterDisplay)
                Text(String(format: "EV %+.1f", camera.exposureBiasEV))
                    .foregroundStyle(abs(camera.exposureBiasEV) > 0.05 ? .yellow : .white.opacity(0.7))
                if camera.telemetry.is10BitPreview {
                    Text("10-BIT HLG")
                        .foregroundStyle(.cyan)
                }
                Text(settings.sdrTransferFunction == .sRGB ? "sRGB" : "γ2.2")
                    .foregroundStyle(.mint)
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.7))

            // Lens Switcher + Compact EV Slider
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    ForEach(camera.availableLenses) { lens in
                        Button {
                            camera.switchLens(to: lens)
                        } label: {
                            Text(lens.rawValue)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(camera.activeLens == lens ? .black : .white)
                                .frame(width: 38, height: 28)
                                .background(
                                    camera.activeLens == lens ? Color.yellow : Color.white.opacity(0.14),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                // Quick camera exposure compensation (great for RAW ETTR)
                HStack(spacing: 6) {
                    Image(systemName: "plusminus.circle")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                    Slider(
                        value: Binding(
                            get: { Double(camera.exposureBiasEV) },
                            set: { camera.setExposureBias(Float($0)) }
                        ),
                        in: -3.0...3.0,
                        step: 0.1
                    )
                    .tint(.yellow)
                    .frame(width: 115)
                    if abs(camera.exposureBiasEV) > 0.05 {
                        Button("0") {
                            camera.setExposureBias(0)
                        }
                        .font(.caption2.bold())
                        .foregroundStyle(.yellow)
                    }
                }
            }
            .padding(.horizontal, 18)

            // Primary Shutter Bar
            HStack {
                // RAW Lab / Recent Capture Thumbnail
                Button {
                    showDevelopLab = true
                } label: {
                    ZStack {
                        if let thumb = latestThumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Color.white.opacity(0.35), lineWidth: 1)
                                )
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
                }
                .buttonStyle(.plain)

                Spacer()

                // Shutter Button
                Button {
                    let haptic = UIImpactFeedbackGenerator(style: .medium)
                    haptic.impactOccurred()
                    camera.capturePhoto(settings: settings)
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white, lineWidth: 4)
                            .frame(width: 74, height: 74)
                        Circle()
                            .fill(camera.isCapturing ? Color.yellow : Color.white)
                            .frame(width: camera.isCapturing ? 56 : 62, height: camera.isCapturing ? 56 : 62)
                            .animation(.easeOut(duration: 0.12), value: camera.isCapturing)
                        if camera.isProcessing {
                            ProgressView()
                                .tint(.black)
                        }
                    }
                }
                .disabled(camera.isCapturing)
                .buttonStyle(.plain)

                Spacer()

                // Prism Controls Sheet Button
                Button {
                    showPrismSheet = true
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 20, weight: .semibold))
                        Text("Prism")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 28)
        }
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

    private func showFocusReticle(at point: CGPoint) {
        withAnimation(.easeOut(duration: 0.15)) {
            focusReticlePoint = point
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.25)) {
                    focusReticlePoint = nil
                }
            }
        }
    }

    private var permissionDeniedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 42))
                .foregroundStyle(.yellow)
            Text("Camera Access Required")
                .font(.title3.bold())
            Text("PrismCam needs camera access to capture pure RAW sensor data and process it through Prism tonemapping.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.yellow)
            .foregroundStyle(.black)
        }
    }
}
