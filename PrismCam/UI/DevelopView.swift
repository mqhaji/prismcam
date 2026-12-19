import Metal
import SwiftUI
import UniformTypeIdentifiers

/// Non-destructive RAW Lab: inspect captured DNGs (or import any DNG from Files) in true XDR EDR,
/// compare SDR vs HDR with a live split slider, re-tune Prism, and re-export to Photos.
///
/// Laid out like the Photos editor: the photo owns all space above a fixed-height
/// `PhotosStyleEditorDock`, so nothing ever covers or resizes it while a control is adjusted.
///
/// Always pushed onto `GalleryView`'s `NavigationStack`, which provides the Back button.
struct DevelopView: View {
    @Binding private var records: [CapturedPhotoRecord]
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
    /// Clears the current status message after its display time.
    @State private var statusTask: Task<Void, Never>?
    @State private var didLoadInitialContent = false
    @State private var activeImportURL: URL?
    @State private var shareItem: ShareSheetItem?
    @State private var showDeleteConfirmation = false
    /// Current DNG load + demosaic. Serialized: each new decode cancels and then awaits the previous
    /// one, so at most one `CIRAWFilter` demosaic runs at a time and stale results are never shown.
    @State private var decodeTask: Task<Void, Never>?
    /// Current off-main Flight-First Oklab solve (cache misses only).
    @State private var resolveTask: Task<Void, Never>?

    /// A DNG imported from Files to develop when no saved record is selected.
    private let importedDNGURL: URL?

    private let rawProcessor = RAWProcessor()
    private let photoExporter = PhotoExporter()

    init(
        records: Binding<[CapturedPhotoRecord]>,
        initialRecord: CapturedPhotoRecord?,
        defaultSettings: PrismSettings,
        importedDNGURL: URL? = nil
    ) {
        self._records = records
        self.importedDNGURL = importedDNGURL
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

    // MARK: - Layout

    var body: some View {
        VStack(spacing: 0) {
            photoCanvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)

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
            ToolbarItem(placement: .principal) {
                previewModePicker
            }
            ToolbarItem(placement: .topBarTrailing) {
                moreMenu
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .confirmationAction) {
                exportMenu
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
        .onChange(of: DemosaicSettings(settings)) { _, _ in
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
            Text(
                """
                The saved DNG, exported photo, and thumbnail are removed from PrismCam. \
                Copies already saved to Photos are not affected.
                """
            )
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
                showStatus(nil)
                activeDNGData = nil
                resetZoom()
                scheduleDecode(.file(url, shareable: false))
            }
        }
    }

    // MARK: - Preview Mode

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
            Text("SDR \(settings.sdrTransferFunction.shortLabel)")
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
                    Label("Share RAW (DNG)", systemImage: "doc.badge.arrow.up")
                }
                .disabled(!canShareRAW)
            }

            Section {
                Toggle("HDR Highlight Map", systemImage: "sun.max", isOn: $showHDRHighlights)
                    .disabled(effectiveMode == .sdr || linearPreviewTexture == nil)

                Button {
                    showExportSettings = true
                } label: {
                    Label("Export Settings…", systemImage: "gearshape")
                }
                .disabled(!hasPhoto)

                Menu {
                    Button("Prism Recommended") { settings.resetVisualEdits(to: .prismRecommended) }
                    Button("Neutral Grade") { settings.resetVisualEdits(to: .prismNeutralGrade) }
                } label: {
                    Label("Reset Edits", systemImage: "arrow.counterclockwise")
                }
                .disabled(!hasPhoto)
            }

            if selectedRecord != nil {
                Section {
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        Label("Delete Photo", systemImage: "trash")
                    }
                    .tint(.red)
                    .disabled(isExporting)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .tint(.white)
        .accessibilityLabel("More")
    }

    private var exportMenu: some View {
        Menu {
            Button {
                reExportToPhotos(as: .hdr)
            } label: {
                Text("Export HDR")
                Text(hdrExportSubtitle)
                Image(systemName: "sparkles")
            }
            .disabled(!settings.rendersHDR)

            Button {
                reExportToPhotos(as: .sdr)
            } label: {
                Text("Export SDR")
                Text("\(settings.sdrExportFormat.displayName) · \(settings.sdrTransferFunction.shortLabel)")
                Image(systemName: "photo")
            }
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

    private var hdrExportSubtitle: String {
        guard settings.rendersHDR else { return "Set HDR Peak above 0 EV" }
        return String(format: "%@ · +%.2f EV", settings.hdrExportFormat.displayName, settings.hdrPeakStops)
    }

    private var rawShareURL: URL? {
        if let record = selectedRecord {
            return GalleryStore.shared.dngFileURL(for: record)
        }
        return activeImportURL
    }

    private func share(_ url: URL?) {
        if let url {
            shareItem = ShareSheetItem(urls: [url])
        } else {
            showStatus("That file is no longer available.")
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
                    zoom =
                        zoom.isZoomed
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

    // MARK: - Empty State

    @ViewBuilder
    private var emptyState: some View {
        if selectedRecord != nil {
            ContentUnavailableView(
                activeDNGData == nil ? "No RAW File" : "RAW Could Not Be Opened",
                systemImage: "camera.aperture",
                description: Text("This photo can't be developed, but its saved version can still be shared.")
            )
        } else {
            ContentUnavailableView {
                Label("No RAW Selected", systemImage: "camera.aperture")
            } description: {
                Text("Import a DNG file to develop it with Prism.")
            } actions: {
                Button("Import DNG") { showFileImporter = true }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(.black)
            }
        }
    }

    // MARK: - Split Comparison

    private func splitOverlay(width: CGFloat) -> some View {
        ZStack(alignment: .top) {
            HStack {
                Text("SDR (\(settings.sdrTransferFunction.shortLabel))")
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

    // MARK: - Content Loading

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

    private func selectRecord(_ record: CapturedPhotoRecord) {
        selectedRecord = record
        activeImportURL = nil
        showStatus(nil)
        // Clear immediately so Export can never pair the previous photo's DNG with this record.
        activeDNGData = nil
        resetZoom()
        settings = record.settings
        scheduleResolve(record.settings.flight)
        scheduleDecode(.record(record))
    }

    // MARK: - RAW Decode

    /// The settings `CIRAWFilter` consumes; any change requires a re-demosaic.
    private struct DemosaicSettings: Equatable {
        let luminanceNoiseReduction: Float
        let colorNoiseReduction: Float
        let lensCorrectionEnabled: Bool
        let highlightRecoveryEnabled: Bool

        init(_ settings: PrismSettings) {
            luminanceNoiseReduction = settings.luminanceNoiseReduction
            colorNoiseReduction = settings.colorNoiseReduction
            lensCorrectionEnabled = settings.lensCorrectionEnabled
            highlightRecoveryEnabled = settings.highlightRecoveryEnabled
        }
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
                    showStatus("Could not read the imported DNG.")
                    return
                }
                activeImportURL = shareable ? url : nil
                activeDNGData = loaded
                dngData = loaded
            }

            // Read settings after any wait / load so the latest values are used.
            let decodeSettings = settings
            let result: Result<DecodedPreviewTexture, any Error> = await Task.detached(priority: .userInitiated) {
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
                if DemosaicSettings(decodeSettings) != DemosaicSettings(settings) {
                    scheduleDecode(.data(dngData))
                }
            case .failure(let error):
                isDecoding = false
                showStatus(error.localizedDescription)
            }
        }
    }

    // MARK: - Prism Matrices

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

    // MARK: - Export & Delete

    /// Exports the current grade as HDR or SDR. `settings` stay untouched, so both can be exported in turn.
    private func reExportToPhotos(as range: ExportDynamicRange) {
        guard let dng = activeDNGData else { return }
        isExporting = true
        showStatus("Rendering full-res RAW through Prism…")
        let currentSettings = settings
        let sourceRecord = selectedRecord

        Task(priority: .userInitiated) {
            do {
                let exported = try await Self.exportAndSave(
                    dngData: dng,
                    sourceRecord: sourceRecord,
                    settings: currentSettings,
                    range: range,
                    processor: rawProcessor,
                    exporter: photoExporter
                )
                records = exported.records
                // Only re-point the selection if the user is still on the exported photo.
                if let record = exported.record, selectedRecord?.id == sourceRecord?.id {
                    selectedRecord = record
                    activeImportURL = nil
                }
                isExporting = false
                let summary = exported.metrics.exportSummary(for: range, settings: currentSettings)
                showStatus("Exported \(summary)", dismissAfter: .seconds(2.8))
            } catch {
                isExporting = false
                showStatus("Export failed: \(error.localizedDescription)")
            }
        }
    }

    /// Renders and exports off the main actor, then persists the result so the gallery grid shows the new
    /// rendition, settings, and exact shareable file. Imported DNGs become new gallery records on first export.
    /// Returns only records and metrics, so every full-resolution texture and encoded buffer is released as
    /// soon as the photo is saved.
    @concurrent
    nonisolated private static func exportAndSave(
        dngData: Data,
        sourceRecord: CapturedPhotoRecord?,
        settings: PrismSettings,
        range: ExportDynamicRange,
        processor: RAWProcessor,
        exporter: PhotoExporter
    ) async throws -> (record: CapturedPhotoRecord?, records: [CapturedPhotoRecord], metrics: HDRFrameMetrics) {
        let processed = try processor.processRAWForExport(dngData: dngData, settings: settings, range: range)
        let exportedBytes = try await exporter.exportToPhotos(
            result: processed,
            rawDNGData: dngData,
            settings: settings,
            range: range
        )
        let fileFormat = settings.exportFileFormat(for: range)

        let store = GalleryStore.shared
        let record: CapturedPhotoRecord?
        if let sourceRecord {
            record = store.update(
                record: sourceRecord,
                exportedData: exportedBytes,
                fileFormat: fileFormat,
                settings: settings,
                metrics: processed.hdrMetrics
            )
        } else {
            record = store.saveCapture(
                rawDNGData: dngData,
                exportedData: exportedBytes,
                fileFormat: fileFormat,
                settings: settings,
                metrics: processed.hdrMetrics
            )
        }
        return (record, store.loadRecords(), processed.hdrMetrics)
    }

    /// Replaces the status message and any pending dismissal, so an older timer never clears a newer message.
    private func showStatus(_ message: String?, dismissAfter delay: Duration? = nil) {
        statusTask?.cancel()
        statusTask = nil
        statusMessage = message
        guard let delay else { return }
        statusTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            statusMessage = nil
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
            dismiss()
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
