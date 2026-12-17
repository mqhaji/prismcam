import Metal
import SwiftUI
import UniformTypeIdentifiers

/// Non-destructive RAW Lab: inspect captured DNGs (or import any DNG from Files) in true XDR EDR,
/// compare SDR vs HDR with a live split slider, re-tune Prism, and re-export to Photos.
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
    @State private var showControls = false
    @State private var showFileImporter = false
    @State private var splitEnabled = true
    @State private var splitPosition: Float = 0.5
    @State private var showHDRHighlights = false
    @State private var previewSDRMode = false
    @State private var statusMessage: String?

    private let rawProcessor = RAWProcessor()
    private let photoExporter = PhotoExporter()

    public init(
        records: Binding<[CapturedPhotoRecord]>,
        initialRecord: CapturedPhotoRecord?,
        defaultSettings: PrismSettings
    ) {
        self._records = records
        self._selectedRecord = State(initialValue: initialRecord)
        let startSettings = initialRecord?.settings ?? defaultSettings
        self._settings = State(initialValue: startSettings)
        self._resolvedMatrices = State(initialValue: PrismPrimaryAuthoring.resolve(startSettings.flight))
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    // Main EDR Preview Stage
                    GeometryReader { geo in
                        ZStack {
                            if let tex = linearPreviewTexture {
                                EDRStaticPreviewView(
                                    linearTexture: tex,
                                    settings: settings,
                                    resolvedMatrices: resolvedMatrices,
                                    splitPosition: splitEnabled ? splitPosition : 0.0,
                                    showHDRHighlights: showHDRHighlights,
                                    previewSDRMode: previewSDRMode
                                )
                            } else if isDecoding {
                                ProgressView("Demosaicing Linear RAW…")
                                    .tint(.yellow)
                            } else {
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

                            if splitEnabled && linearPreviewTexture != nil {
                                splitOverlay(width: geo.size.width)
                            }

                            if let msg = statusMessage {
                                VStack {
                                    Text(msg)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(.ultraThinMaterial, in: Capsule())
                                        .padding(.top, 10)
                                    Spacer()
                                }
                            }
                        }
                    }

                    // Quick inline HDR Headroom & Exposure Strip
                    if linearPreviewTexture != nil {
                        quickTuningBar
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color.white.opacity(0.06))
                    }

                    // Recent Captures Filmstrip
                    if !records.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(records) { rec in
                                    Button {
                                        selectRecord(rec)
                                    } label: {
                                        ZStack(alignment: .bottomTrailing) {
                                            if let img = GalleryStore.shared.thumbnailImage(for: rec) {
                                                Image(uiImage: img)
                                                    .resizable()
                                                    .scaledToFill()
                                                    .frame(width: 56, height: 56)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                            } else {
                                                RoundedRectangle(cornerRadius: 8)
                                                    .fill(Color.white.opacity(0.1))
                                                    .frame(width: 56, height: 56)
                                            }
                                            if rec.dngFileName != nil {
                                                Text("RAW")
                                                    .font(.system(size: 8, weight: .bold))
                                                    .padding(.horizontal, 3)
                                                    .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 3))
                                                    .padding(3)
                                            }
                                        }
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .stroke(selectedRecord?.id == rec.id ? Color.yellow : Color.clear, lineWidth: 2)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                        .background(Color.black)
                    }
                }
            }
            .navigationTitle("Prism RAW Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showFileImporter = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }

                    Button {
                        showControls = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }

                    Button {
                        reExportToPhotos()
                    } label: {
                        if isExporting {
                            ProgressView()
                        } else {
                            Text("Export")
                                .fontWeight(.semibold)
                                .foregroundStyle(.yellow)
                        }
                    }
                    .disabled(activeDNGData == nil || isExporting)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            if let rec = selectedRecord {
                selectRecord(rec)
            }
        }
        .onChange(of: settings.flight) { _, newFlight in
            resolvedMatrices = PrismPrimaryAuthoring.resolve(newFlight)
        }
        .onChange(of: rawDemosaicTrigger) { _, _ in
            if let data = activeDNGData {
                decodePreview(dngData: data)
            }
        }
        .sheet(isPresented: $showControls) {
            PrismControlsSheet(settings: $settings, resolvedMatrices: resolvedMatrices)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.rawImage, UTType(filenameExtension: "dng") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) {
                    selectedRecord = nil
                    activeDNGData = data
                    decodePreview(dngData: data)
                }
            }
        }
    }

    private var rawDemosaicTrigger: String {
        "\(settings.luminanceNoiseReduction)|\(settings.colorNoiseReduction)|\(settings.lensCorrectionEnabled)|\(settings.highlightRecoveryEnabled)|\(settings.whiteBalanceTempOffset)|\(settings.whiteBalanceTintOffset)"
    }

    private var quickTuningBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Toggle("SDR|HDR", isOn: $splitEnabled)
                    .toggleStyle(.button)
                    .font(.caption.weight(.semibold))
                    .tint(.yellow)

                Toggle("HDR >1.0", isOn: $showHDRHighlights)
                    .toggleStyle(.button)
                    .font(.caption.weight(.semibold))
                    .tint(.pink)

                Toggle("SDR Only", isOn: $previewSDRMode)
                    .toggleStyle(.button)
                    .font(.caption.weight(.semibold))
                    .tint(.cyan)

                Spacer()

                Text(String(format: "+%.2f EV", settings.hdrPeakStops))
                    .font(.caption.monospacedDigit().bold())
                    .foregroundStyle(.yellow)
            }

            HStack(spacing: 10) {
                Text("HDR Peak")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 58, alignment: .leading)
                Slider(value: $settings.hdrPeakStops, in: 0.0...3.0, step: 0.05)
                    .tint(.yellow)
            }

            HStack(spacing: 10) {
                Text("Exposure")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 58, alignment: .leading)
                Slider(value: $settings.exposureEV, in: -3.0...3.0, step: 0.05)
                    .tint(.yellow)
                Text(String(format: "%+.2f", settings.exposureEV))
                    .font(.caption2.monospacedDigit())
                    .frame(width: 40, alignment: .trailing)
            }
        }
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

    private func selectRecord(_ record: CapturedPhotoRecord) {
        selectedRecord = record
        settings = record.settings
        resolvedMatrices = PrismPrimaryAuthoring.resolve(record.settings.flight)
        if let dng = GalleryStore.shared.dngData(for: record) {
            activeDNGData = dng
            decodePreview(dngData: dng)
        } else {
            activeDNGData = nil
            linearPreviewTexture = nil
            statusMessage = "This capture was not a RAW DNG."
        }
    }

    private func decodePreview(dngData: Data) {
        isDecoding = true
        let currentSettings = settings
        let processor = rawProcessor
        Task.detached(priority: .userInitiated) {
            do {
                let decoded = try processor.decodeLinearRAWToTexture(
                    dngData: dngData,
                    settings: currentSettings,
                    scaleFactor: 0.5
                )
                await MainActor.run {
                    self.linearPreviewTexture = decoded.texture
                    self.isDecoding = false
                }
            } catch {
                await MainActor.run {
                    self.isDecoding = false
                    self.statusMessage = error.localizedDescription
                }
            }
        }
    }

    private func reExportToPhotos() {
        guard let dng = activeDNGData else { return }
        isExporting = true
        statusMessage = "Rendering full-res RAW through Prism…"
        let currentSettings = settings
        let processor = rawProcessor
        let exporter = photoExporter

        Task.detached(priority: .userInitiated) {
            do {
                let processed = try processor.processRAWForExport(dngData: dng, settings: currentSettings)
                _ = try await exporter.exportToPhotos(
                    result: processed,
                    rawDNGData: dng,
                    settings: currentSettings
                )
                await MainActor.run {
                    self.isExporting = false
                    self.statusMessage = String(
                        format: "Exported HDR (+%.2f EV · %.1f%% HDR) + γ2.2 SDR",
                        processed.hdrMetrics.peakStopsAboveSDR,
                        processed.hdrMetrics.percentPixelsInHDR
                    )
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
