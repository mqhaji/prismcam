import Metal
import SwiftUI
import UniformTypeIdentifiers

/// Non-destructive RAW Lab: inspect captured DNGs (or import any DNG from Files) in true XDR EDR,
/// compare SDR vs HDR with a live split slider, re-tune Prism, and re-export to Photos.
///
/// Laid out like the Photos editor: the photo owns all space above a fixed-height
/// `PhotosStyleEditorDock`, so nothing ever covers or resizes it while a control is adjusted.
public struct DevelopView: View {
    @Binding public var records: [CapturedPhotoRecord]
    @Environment(\.dismiss) private var dismiss

    @State private var selectedRecord: CapturedPhotoRecord?
    @State private var activeDNGData: Data?
    @State private var settings: PrismSettings
    @State private var resolvedMatrices: PrismResolvedMatrices

    @State private var linearPreviewTexture: MTLTexture?
    @State private var isDecoding = false
    @State private var isExporting = false
    @State private var showFileImporter = false
    @State private var showExportSettings = false
    @State private var previewMode: PreviewDisplayMode = .hdr
    @State private var splitPosition: Float = 0.5
    @State private var showHDRHighlights = false
    /// True while the photo is held to compare against SDR. Gesture state, so it always snaps back.
    @GestureState private var isHoldingSDRPreview = false
    @State private var zoom = PhotoZoom.identity
    /// Zoom when the current pinch began; the pinch is applied relative to it.
    @State private var pinchStartZoom: PhotoZoom?
    /// Drag translation already applied to `zoom` by the current pan.
    @State private var appliedPanTranslation: CGSize?
    /// Gesture state, so both reset even when the system cancels the gesture.
    @GestureState private var isPinching = false
    @GestureState private var isPanning = false
    @State private var statusMessage: String?
    @State private var didLoadInitialContent = false
    @State private var activeImportURL: URL?
    @State private var shareItem: ShareSheetItem?
    @State private var showDeleteConfirmation = false
    /// Current DNG load + demosaic. Serialized: each new decode cancels and then awaits the previous
    /// one, so at most one `CIRAWFilter` demosaic runs at a time and stale results are never shown.
    @State private var decodeTask: Task<Void, Never>?
    /// Current off-main Flight-First Oklab solve (cache misses only).
    @State private var resolveTask: Task<Void, Never>?

    /// True when pushed inside an existing `NavigationStack` (e.g. `GalleryView`),
    /// so the system Back button is used instead of a wrapping stack + Close button.
    private let embeddedInNavigation: Bool
    /// A DNG imported from Files to develop when no saved record is selected.
    private let importedDNGURL: URL?

    private let rawProcessor = RAWProcessor()
    private let photoExporter = PhotoExporter()

    public init(
        records: Binding<[CapturedPhotoRecord]>,
        initialRecord: CapturedPhotoRecord?,
        defaultSettings: PrismSettings,
        importedDNGURL: URL? = nil,
        embeddedInNavigation: Bool = false
    ) {
        self._records = records
        self.importedDNGURL = importedDNGURL
        self.embeddedInNavigation = embeddedInNavigation
        self._selectedRecord = State(initialValue: initialRecord)
        let startSettings = initialRecord?.settings ?? defaultSettings
        self._settings = State(initialValue: startSettings)
        // Never run the LM solver in `init` (re-evaluated by the parent's body); a cache miss
        // starts from Prism Default and is solved off the main thread in `onAppear`.
        self._resolvedMatrices = State(
            initialValue: PrismPrimaryAuthoring.cachedResolve(startSettings.flight)
                ?? PrismPrimaryAuthoring.cachedResolve(.prismDefault)
                ?? PrismPrimaryAuthoring.resolve(.prismDefault)
        )
    }

    public var body: some View {
        if embeddedInNavigation {
            labContent
        } else {
            NavigationStack {
                labContent
            }
        }
    }

    private var effectiveMode: PreviewDisplayMode {
        previewMode.effective(for: settings)
    }

    /// Mode actually drawn: `effectiveMode`, except SDR while the photo is held to compare.
    private var renderedMode: PreviewDisplayMode {
        isComparingSDR ? .sdr : effectiveMode
    }

    /// Hold-to-compare only applies to the unzoomed HDR photo, where a drag has no other meaning.
    private var canCompareSDR: Bool {
        effectiveMode == .hdr && !zoom.isZoomed && !isPinching
    }

    private var isComparingSDR: Bool {
        isHoldingSDRPreview && canCompareSDR
    }

    private var isSDROnly: Bool {
        PreviewDisplayMode.isSDROnly(settings)
    }

    private var labContent: some View {
        VStack(spacing: 0) {
            photoCanvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            // The gallery grid already handles photo navigation when embedded, so the strip
            // only appears standalone; otherwise its height goes to the photo.
            if !embeddedInNavigation && records.count > 1 {
                filmstrip
            }

            PhotosStyleEditorDock(settings: $settings, resolvedMatrices: resolvedMatrices)
                .disabled(!hasPhoto)
                .opacity(hasPhoto ? 1.0 : 0.4)
        }
        .background(Color.black.ignoresSafeArea())
        .background(ContentPopGestureDisabler())
        .navigationTitle("RAW Lab")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.black, for: .navigationBar)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
            }
            ToolbarItem(placement: .principal) {
                previewModePicker
            }
            ToolbarItem(placement: .topBarTrailing) {
                moreMenu
            }
            ToolbarItem(placement: .confirmationAction) {
                exportButton
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            loadInitialContentIfNeeded()
        }
        .onDisappear {
            decodeTask?.cancel()
            resolveTask?.cancel()
        }
        .onChange(of: previewMode) { _, newMode in
            if newMode == .sdr {
                showHDRHighlights = false
            }
        }
        .onChange(of: effectiveMode) { _, newMode in
            // Split owns horizontal drags for its divider, so it always shows the whole photo.
            if newMode == .split {
                resetZoom()
            }
        }
        .onChange(of: settings.flight) { _, newFlight in
            scheduleResolve(newFlight)
        }
        .onChange(of: rawDemosaicTrigger) { _, _ in
            // No debounce needed: NR dials commit on release and the rest are single-tap toggles.
            if let data = activeDNGData {
                scheduleDecode(.data(data))
            }
        }
        .sheet(isPresented: $showExportSettings) {
            ExportOptionsSheet(settings: $settings)
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(items: item.urls)
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
        }
        .confirmationDialog(
            "Delete this photo?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Photo", role: .destructive) {
                deleteSelectedRecord()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The saved DNG, exported photo, and thumbnail are removed from PrismCam. Copies already saved to Photos are not affected.")
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.rawImage, UTType(filenameExtension: "dng") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                // Read under security scope on a background task; the URL is not kept for sharing.
                selectedRecord = nil
                activeImportURL = nil
                statusMessage = nil
                activeDNGData = nil
                resetZoom()
                scheduleDecode(.file(url, shareable: false))
            }
        }
    }

    private var rawDemosaicTrigger: String {
        Self.rawDemosaicKey(settings)
    }

    /// The settings `CIRAWFilter` consumes; any change requires a re-demosaic.
    private static func rawDemosaicKey(_ settings: PrismSettings) -> String {
        "\(settings.luminanceNoiseReduction)|\(settings.colorNoiseReduction)|\(settings.lensCorrectionEnabled)|\(settings.highlightRecoveryEnabled)"
    }

    /// Shows the effective mode (SDR when settings carry no HDR headroom) while storing the user's choice.
    private var previewModeBinding: Binding<PreviewDisplayMode> {
        Binding(
            get: { effectiveMode },
            set: { previewMode = $0 }
        )
    }

    private var hasPhoto: Bool {
        linearPreviewTexture != nil || isDecoding
    }

    // MARK: - Top Bar

    @ViewBuilder
    private var previewModePicker: some View {
        if isSDROnly {
            Text(settings.sdrTransferFunction == .sRGB ? "SDR sRGB" : "SDR γ2.2")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.5))
                .accessibilityLabel("SDR only. HDR comparison is unavailable with the current settings.")
        } else {
            Picker("Preview", selection: previewModeBinding) {
                ForEach(PreviewDisplayMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 138)
            .disabled(linearPreviewTexture == nil)
        }
    }

    private var moreMenu: some View {
        // Availability comes from the record; files are only looked up on tap, keeping disk
        // checks out of `body`, which re-evaluates on every tick of a ruler drag.
        let canSharePhoto = selectedRecord?.exportedFileName != nil
        let canShareRAW = selectedRecord.map { $0.dngFileName != nil } ?? (activeImportURL != nil)
        return Menu {
            Section {
                Button {
                    share(selectedRecord.flatMap { GalleryStore.shared.exportedFileURL(for: $0) })
                } label: {
                    Label("Share Photo", systemImage: "square.and.arrow.up")
                }
                .disabled(!canSharePhoto)

                Button {
                    share(rawShareURL)
                } label: {
                    Label("Share Original RAW (.dng)", systemImage: "doc.badge.arrow.up")
                }
                .disabled(!canShareRAW)

                Button {
                    showFileImporter = true
                } label: {
                    Label("Import DNG", systemImage: "folder.badge.plus")
                }
            }

            Section {
                Button {
                    showExportSettings = true
                } label: {
                    Label("Export Settings…", systemImage: "gearshape")
                }
                .disabled(!hasPhoto)
            }

            Section {
                Button {
                    showHDRHighlights.toggle()
                } label: {
                    Label(
                        showHDRHighlights ? "Hide HDR > 1.0 Map" : "Show HDR > 1.0 Map",
                        systemImage: showHDRHighlights ? "checkmark.circle.fill" : "sun.max"
                    )
                }
                .disabled(effectiveMode == .sdr || linearPreviewTexture == nil)
            }

            Section {
                Button {
                    resetVisualEdits(to: .prismRecommended)
                } label: {
                    Label("Reset to Prism Recommended", systemImage: "arrow.counterclockwise")
                }
                Button {
                    resetVisualEdits(to: .prismNeutralGrade)
                } label: {
                    Label("Reset to Neutral Grade", systemImage: "circle.lefthalf.filled")
                }
            }
            .disabled(!hasPhoto)

            if selectedRecord != nil {
                Section {
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        Label("Delete Photo", systemImage: "trash")
                    }
                    .disabled(isExporting)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
    }

    private var exportButton: some View {
        Button {
            reExportToPhotos()
        } label: {
            Text("Export")
                .fontWeight(.semibold)
                .opacity(isExporting ? 0 : 1)
                .overlay {
                    if isExporting { ProgressView() }
                }
        }
        .disabled(activeDNGData == nil || isExporting)
    }

    private var rawShareURL: URL? {
        if let record = selectedRecord {
            return GalleryStore.shared.dngFileURL(for: record)
        }
        return activeImportURL
    }

    private func resetVisualEdits(to preset: PrismSettings) {
        var next = preset
        next.exportFormat = settings.exportFormat
        next.sdrTransferFunction = settings.sdrTransferFunction
        next.sdrOutputGamut = settings.sdrOutputGamut
        next.hdrOutputGamut = settings.hdrOutputGamut
        next.compressionQuality = settings.compressionQuality
        next.saveRawDNGToPhotos = settings.saveRawDNGToPhotos
        next.captureMode = settings.captureMode
        settings = next
    }

    private func share(_ url: URL?) {
        if let url {
            shareItem = ShareSheetItem(urls: [url])
        } else {
            statusMessage = "That file is no longer available."
        }
    }

    // MARK: - Photo Canvas

    private var photoCanvas: some View {
        GeometryReader { geo in
            ZStack {
                if let tex = linearPreviewTexture {
                    ZoomablePhotoPreview(
                        linearTexture: tex,
                        settings: settings,
                        resolvedMatrices: resolvedMatrices,
                        splitPosition: (renderedMode == .split) ? splitPosition : 0.0,
                        showHDRHighlights: (renderedMode != .sdr) && showHDRHighlights,
                        previewSDRMode: (renderedMode == .sdr),
                        zoom: zoom
                    )

                    if effectiveMode == .split {
                        splitOverlay(width: geo.size.width)
                    } else {
                        zoomGestureLayer(
                            canvas: geo.size,
                            imageAspect: CGFloat(tex.width) / CGFloat(max(tex.height, 1))
                        )
                    }
                } else if isDecoding {
                    ProgressView("Demosaicing Linear RAW…")
                        .tint(.yellow)
                } else {
                    emptyState
                }

                if let pill = canvasPillText {
                    Text(pill)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 10)
                        .padding(.horizontal, 16)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private var canvasPillText: String? {
        isComparingSDR ? "SDR Preview" : statusMessage
    }

    /// Press and hold to see the SDR rendition; releasing (or cancelling) returns to HDR.
    private var holdToCompareGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.15)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($isHoldingSDRPreview) { value, isHolding, _ in
                if case .second(true, _) = value {
                    isHolding = true
                }
            }
    }

    // MARK: - Zoom

    /// Transparent touch layer over the photo: pinch, double-tap, pan while zoomed, hold to compare at 1×.
    private func zoomGestureLayer(canvas: CGSize, imageAspect: CGFloat) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(holdToCompareGesture, isEnabled: canCompareSDR)
            .simultaneousGesture(panGesture(canvas: canvas, imageAspect: imageAspect), isEnabled: zoom.isZoomed)
            .simultaneousGesture(pinchGesture(canvas: canvas, imageAspect: imageAspect))
            .simultaneousGesture(doubleTapGesture(canvas: canvas, imageAspect: imageAspect))
            .onChange(of: isPinching) { _, active in
                if !active { pinchStartZoom = nil }
            }
            .onChange(of: isPanning) { _, active in
                if !active { appliedPanTranslation = nil }
            }
            .onChange(of: canvas) { _, newCanvas in
                zoom = zoom.clamped(canvas: newCanvas, imageAspect: imageAspect)
            }
            .accessibilityElement()
            .accessibilityLabel("Photo")
            .accessibilityHint(canCompareSDR ? "Touch and hold to preview SDR." : "")
            .accessibilityZoomAction { action in
                let factor: CGFloat = (action.direction == .zoomIn) ? 1.5 : 1 / 1.5
                zoom = zoom.zoomed(
                    to: zoom.scale * factor,
                    around: CGPoint(x: canvas.width / 2, y: canvas.height / 2),
                    canvas: canvas,
                    imageAspect: imageAspect
                )
            }
    }

    private func pinchGesture(canvas: CGSize, imageAspect: CGFloat) -> some Gesture {
        MagnifyGesture()
            .updating($isPinching) { _, active, _ in active = true }
            .onChanged { value in
                let start = pinchStartZoom ?? zoom
                pinchStartZoom = start
                zoom = start.zoomed(
                    to: start.scale * value.magnification,
                    around: value.startLocation,
                    canvas: canvas,
                    imageAspect: imageAspect
                )
            }
            .onEnded { _ in pinchStartZoom = nil }
    }

    private func panGesture(canvas: CGSize, imageAspect: CGFloat) -> some Gesture {
        DragGesture()
            .updating($isPanning) { _, active, _ in active = true }
            .onChanged { value in
                // The first event is only a baseline, so the recognition distance never shows as a jump.
                // A pinch owns the transform while it is active.
                if let applied = appliedPanTranslation, pinchStartZoom == nil {
                    let delta = CGSize(
                        width: value.translation.width - applied.width,
                        height: value.translation.height - applied.height
                    )
                    zoom = zoom.panned(by: delta, canvas: canvas, imageAspect: imageAspect)
                }
                appliedPanTranslation = value.translation
            }
            .onEnded { _ in appliedPanTranslation = nil }
    }

    private func doubleTapGesture(canvas: CGSize, imageAspect: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2)
            .onEnded { value in
                withAnimation(.snappy(duration: 0.3)) {
                    zoom = zoom.isZoomed
                        ? .identity
                        : zoom.zoomed(
                            to: PhotoZoom.doubleTapScale,
                            around: value.location,
                            canvas: canvas,
                            imageAspect: imageAspect
                        )
                }
            }
    }

    private func resetZoom() {
        zoom = .identity
        pinchStartZoom = nil
        appliedPanTranslation = nil
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.aperture")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("No RAW DNG Selected")
                .font(.headline)
            Text("Shoot a RAW photo or import a .dng file to tune Prism non-destructively.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button("Import DNG File") {
                showFileImporter = true
            }
            .buttonStyle(.borderedProminent)
            .tint(.yellow)
            .foregroundStyle(.black)
        }
    }

    private var filmstrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(records) { rec in
                    Button {
                        selectRecord(rec)
                    } label: {
                        FilmstripThumbnail(record: rec)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(selectedRecord?.id == rec.id ? Color.yellow : Color.clear, lineWidth: 2)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 52)
    }

    private func splitOverlay(width: CGFloat) -> some View {
        ZStack(alignment: .top) {
            HStack {
                Text("SDR (γ2.2)")
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
                Spacer()
                Text(String(format: "HDR (+%.2f EV)", settings.hdrPeakStops))
                    .font(.caption2.bold())
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
            }
            .padding(12)
            .allowsHitTesting(false)

            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            splitPosition = max(0.05, min(0.95, Float(value.location.x / max(1, width))))
                        }
                )
        }
    }

    private func loadInitialContentIfNeeded() {
        guard !didLoadInitialContent else {
            resumeDecodeIfNeeded()
            return
        }
        didLoadInitialContent = true
        scheduleResolve(settings.flight)
        if let rec = selectedRecord {
            selectRecord(rec)
        } else if let url = importedDNGURL {
            selectedRecord = nil
            activeImportURL = nil
            activeDNGData = nil
            scheduleDecode(.file(url, shareable: true))
        }
    }

    /// Re-starts work that `onDisappear` cancelled if the view comes back before it finished.
    private func resumeDecodeIfNeeded() {
        guard linearPreviewTexture == nil || isDecoding else { return }
        if let data = activeDNGData {
            scheduleDecode(.data(data))
        } else if let rec = selectedRecord {
            selectRecord(rec)
        } else if let url = importedDNGURL {
            scheduleDecode(.file(url, shareable: true))
        }
    }

    private func deleteSelectedRecord() {
        guard let record = selectedRecord else { return }
        let ids: Set<UUID> = [record.id]
        Task {
            let remaining = await Task.detached(priority: .userInitiated) {
                GalleryStore.shared.delete(ids: ids)
            }.value
            records = remaining
            if embeddedInNavigation {
                dismiss()
            } else if let next = remaining.first {
                selectRecord(next)
            } else {
                decodeTask?.cancel()
                decodeTask = nil
                isDecoding = false
                selectedRecord = nil
                activeDNGData = nil
                linearPreviewTexture = nil
            }
        }
    }

    private func selectRecord(_ record: CapturedPhotoRecord) {
        selectedRecord = record
        activeImportURL = nil
        statusMessage = nil
        // Clear immediately so Export can never pair the previous photo's DNG with this record.
        activeDNGData = nil
        resetZoom()
        settings = record.settings
        scheduleResolve(record.settings.flight)
        scheduleDecode(.record(record))
    }

    /// Where the DNG bytes for a decode come from. Disk reads always happen off the main thread.
    private enum DNGSource: Sendable {
        /// Already-loaded bytes (re-demosaic after an NR / lens / highlight change).
        case data(Data)
        /// A saved gallery record's DNG.
        case record(CapturedPhotoRecord)
        /// An imported file; `shareable` keeps the URL for "Share Original RAW".
        case file(URL, shareable: Bool)
    }

    /// Loads (if needed) and demosaics a DNG into the preview texture on a background task.
    /// Cancels any previous decode, then waits for it to finish so demosaics never overlap
    /// (bounded GPU / memory use), and drops results that a newer request superseded.
    private func scheduleDecode(_ source: DNGSource) {
        let previous = decodeTask
        previous?.cancel()
        isDecoding = true
        let processor = rawProcessor

        decodeTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }

            let dngData: Data
            switch source {
            case .data(let data):
                dngData = data
            case .record(let record):
                let loaded = await Task.detached(priority: .userInitiated) {
                    GalleryStore.shared.dngData(for: record)
                }.value
                guard !Task.isCancelled else { return }
                guard let loaded else {
                    activeDNGData = nil
                    linearPreviewTexture = nil
                    isDecoding = false
                    statusMessage = "This capture was not a RAW DNG."
                    return
                }
                activeDNGData = loaded
                dngData = loaded
            case .file(let url, let shareable):
                let loaded = await Task.detached(priority: .userInitiated) { () -> Data? in
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    return try? Data(contentsOf: url)
                }.value
                guard !Task.isCancelled else { return }
                guard let loaded else {
                    isDecoding = false
                    statusMessage = "Could not read the imported DNG."
                    return
                }
                activeImportURL = shareable ? url : nil
                activeDNGData = loaded
                dngData = loaded
            }

            // Read settings after any wait / load so the latest values are used.
            let decodeSettings = settings
            let result = await Task.detached(priority: .userInitiated) { () -> Result<DecodedPreviewTexture, any Error> in
                do {
                    // 0.35× (~1410 px wide on a 12 MP sensor) still exceeds the 1170 px iPhone 13 Pro
                    // screen; half-float keeps the preview unbounded at a quarter of the old bandwidth.
                    // Export stays full-res `.rgba32Float` via `processRAWForExport`.
                    let decoded = try processor.decodeLinearRAWToTexture(
                        dngData: dngData,
                        settings: decodeSettings,
                        scaleFactor: 0.35,
                        pixelFormat: .rgba16Float
                    )
                    return .success(DecodedPreviewTexture(texture: decoded.texture))
                } catch {
                    return .failure(error)
                }
            }.value
            guard !Task.isCancelled else { return }

            switch result {
            case .success(let decoded):
                linearPreviewTexture = decoded.texture
                isDecoding = false
                // A RAW setting changed while this decode ran (e.g. while the DNG was loading): catch up.
                if Self.rawDemosaicKey(decodeSettings) != rawDemosaicTrigger {
                    scheduleDecode(.data(dngData))
                }
            case .failure(let error):
                isDecoding = false
                statusMessage = error.localizedDescription
            }
        }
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

    private func reExportToPhotos() {
        guard let dng = activeDNGData else { return }
        isExporting = true
        statusMessage = "Rendering full-res RAW through Prism…"
        let currentSettings = settings
        let sourceRecord = selectedRecord
        let processor = rawProcessor
        let exporter = photoExporter

        Task.detached(priority: .userInitiated) {
            do {
                let processed = try processor.processRAWForExport(dngData: dng, settings: currentSettings)
                let exportedBytes = try await exporter.exportToPhotos(
                    result: processed,
                    rawDNGData: dng,
                    settings: currentSettings
                )

                // Persist the re-export so the gallery grid shows the new rendition, settings, and
                // exact shareable file. Imported DNGs become new gallery records on first export.
                let store = GalleryStore.shared
                let persisted: CapturedPhotoRecord?
                if let record = sourceRecord {
                    persisted = store.update(
                        record: record,
                        exportedData: exportedBytes,
                        settings: currentSettings,
                        metrics: processed.hdrMetrics
                    )
                } else {
                    persisted = store.saveCapture(
                        rawDNGData: dng,
                        exportedData: exportedBytes,
                        settings: currentSettings,
                        metrics: processed.hdrMetrics
                    )
                }
                let refreshed = store.loadRecords()

                await MainActor.run {
                    self.records = refreshed
                    // Only re-point the selection if the user is still on the exported photo.
                    if let persisted, self.selectedRecord?.id == sourceRecord?.id {
                        self.selectedRecord = persisted
                        self.activeImportURL = nil
                    }
                    self.isExporting = false
                    if currentSettings.exportFormat.includesHDRGainMap && currentSettings.hdrPeakStops > 0.05 {
                        self.statusMessage = String(
                            format: "Exported HDR (+%.2f EV · %.1f%% HDR) + γ2.2 SDR",
                            processed.hdrMetrics.peakStopsAboveSDR,
                            processed.hdrMetrics.percentPixelsInHDR
                        )
                    } else {
                        let tfLabel = currentSettings.sdrTransferFunction == .sRGB ? "sRGB" : "γ2.2"
                        self.statusMessage = "Exported \(tfLabel) SDR photo"
                    }
                }
                try? await Task.sleep(nanoseconds: 2_800_000_000)
                await MainActor.run {
                    self.statusMessage = nil
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.statusMessage = "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Zoomable Preview

/// Feeds SwiftUI's interpolated zoom to the Metal preview on every animation frame
/// (a `UIViewRepresentable` would otherwise jump straight to the final value).
private struct ZoomablePhotoPreview: View, @MainActor Animatable {
    let linearTexture: MTLTexture
    let settings: PrismSettings
    let resolvedMatrices: PrismResolvedMatrices
    let splitPosition: Float
    let showHDRHighlights: Bool
    let previewSDRMode: Bool
    var zoom: PhotoZoom

    var animatableData: AnimatablePair<CGFloat, CGSize.AnimatableData> {
        get { AnimatablePair(zoom.scale, zoom.offset.animatableData) }
        set {
            zoom.scale = newValue.first
            zoom.offset.animatableData = newValue.second
        }
    }

    var body: some View {
        EDRStaticPreviewView(
            linearTexture: linearTexture,
            settings: settings,
            resolvedMatrices: resolvedMatrices,
            splitPosition: splitPosition,
            showHDRHighlights: showHDRHighlights,
            previewSDRMode: previewSDRMode,
            zoom: zoom
        )
    }
}

// MARK: - Decoded Preview Handoff

/// Carries a freshly demosaiced preview texture from the background decode to the main actor.
/// `@unchecked Sendable` is sound: the GPU render into the texture has completed
/// (`waitUntilCompleted`) before it is wrapped, and it is only ever read afterwards.
private struct DecodedPreviewTexture: @unchecked Sendable {
    let texture: MTLTexture
}

// MARK: - Filmstrip Thumbnail

/// Filmstrip cell that never touches disk in `body`: shows the in-memory cached thumbnail
/// instantly, otherwise loads + decodes it on a background task.
private struct FilmstripThumbnail: View {
    let record: CapturedPhotoRecord

    @State private var image: UIImage?

    var body: some View {
        // The cache is authoritative (invalidated + re-seeded on re-export); `image` covers evictions.
        let shown = GalleryStore.shared.cachedThumbnail(for: record) ?? image
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.1))
            if let shown {
                Image(uiImage: shown)
                    .resizable()
                    .scaledToFill()
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: record) {
            let loaded = await GalleryStore.shared.loadThumbnail(for: record)
            if !Task.isCancelled {
                image = loaded
            }
        }
    }
}

// MARK: - Content Swipe-Back

/// Turns off the navigation controller's swipe-back-from-anywhere gesture while the editor is on
/// screen, so horizontal drags on the ruler, dials, and split divider never pop the view.
/// The standard left-edge swipe and Back button keep working.
private struct ContentPopGestureDisabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private weak var gesture: UIGestureRecognizer?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            gesture = navigationController?.interactiveContentPopGestureRecognizer
            gesture?.isEnabled = false
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            gesture?.isEnabled = true
        }
    }
}
