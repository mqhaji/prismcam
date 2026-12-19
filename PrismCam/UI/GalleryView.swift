import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Routes

/// Navigation destinations inside the gallery's `NavigationStack`.
enum GalleryRoute: Hashable {
    /// Develop a saved capture in the RAW Lab.
    case record(UUID)
    /// Develop a DNG imported from Files (copied into a temporary sandbox location).
    case importedDNG(URL)
}

// MARK: - Gallery

/// Full-screen dark-room grid of saved Prism captures with RAW Lab navigation,
/// native sharing of the exact exported files, and single / multi-select delete.
struct GalleryView: View {
    @Binding private var records: [CapturedPhotoRecord]
    private let defaultSettings: PrismSettings

    @Environment(\.dismiss) private var dismiss

    @State private var path: [GalleryRoute]
    @State private var isSelecting = false
    @State private var selection: Set<UUID> = []
    @State private var shareItem: ShareSheetItem?
    @State private var pendingDeleteIDs: Set<UUID> = []
    @State private var showDeleteConfirmation = false
    @State private var showFileImporter = false
    @State private var isImporting = false
    @State private var statusMessage: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    /// - Parameter initialRecordID: Photo to open on top of the grid, like tapping the Camera app's
    ///   thumbnail; its Back button leads to the grid. `nil` opens the grid (or empty state) itself.
    init(
        records: Binding<[CapturedPhotoRecord]>,
        defaultSettings: PrismSettings,
        initialRecordID: UUID? = nil
    ) {
        self._records = records
        self.defaultSettings = defaultSettings
        self._path = State(initialValue: initialRecordID.map { [.record($0)] } ?? [])
    }

    /// Oldest first, so the grid ends with the newest photo at the bottom right like Photos.
    private var chronologicalRecords: [CapturedPhotoRecord] {
        records.sorted { $0.date < $1.date }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Color.black.ignoresSafeArea()

                if records.isEmpty {
                    emptyState
                } else {
                    grid
                }

                if isImporting {
                    ProgressView("Importing DNG…")
                        .tint(.yellow)
                        .padding(20)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                    .allowsHitTesting(false)
                }
            }
            .navigationTitle(isSelecting ? selectionTitle : "Gallery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.black, for: .navigationBar)
            .toolbar { topBar }
            .safeAreaInset(edge: .bottom) {
                if isSelecting {
                    selectionActionBar
                }
            }
            .navigationDestination(for: GalleryRoute.self) { route in
                destination(for: route)
            }
        }
        .preferredColorScheme(.dark)
        .tint(.yellow)
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(items: item.urls)
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
        }
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(
                pendingDeleteIDs.count == 1 ? "Delete Photo" : "Delete \(pendingDeleteIDs.count) Photos",
                role: .destructive
            ) {
                performDelete(ids: pendingDeleteIDs)
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteIDs = []
            }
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
                importDNG(from: url)
            }
        }
    }

    // MARK: - Grid

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(chronologicalRecords) { record in
                    GalleryTile(
                        record: record,
                        isSelecting: isSelecting,
                        isSelected: selection.contains(record.id)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleTap(on: record)
                    }
                    .contextMenu {
                        contextMenu(for: record)
                    }
                    .accessibilityAddTraits(.isButton)
                }
            }
            .padding(.top, 2)
        }
        .scrollIndicators(.hidden)
        // Open at the newest photos; a grid shorter than the screen still starts at the top.
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.top, for: .alignment)
    }

    @ViewBuilder
    private func contextMenu(for record: CapturedPhotoRecord) -> some View {
        Button {
            openInLab(record)
        } label: {
            Label("Open in RAW Lab", systemImage: "camera.aperture")
        }

        let exportedURL = GalleryStore.shared.exportedFileURL(for: record)
        Button {
            if let exportedURL { shareItem = ShareSheetItem(urls: [exportedURL]) }
        } label: {
            Label("Share Photo", systemImage: "square.and.arrow.up")
        }
        .disabled(exportedURL == nil)

        if record.dngFileName != nil {
            let dngURL = GalleryStore.shared.dngFileURL(for: record)
            Button {
                if let dngURL { shareItem = ShareSheetItem(urls: [dngURL]) }
            } label: {
                Label("Share Original RAW (.dng)", systemImage: "doc.badge.arrow.up")
            }
            .disabled(dngURL == nil)
        }

        Divider()

        Button(role: .destructive) {
            requestDelete(ids: [record.id])
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.stack")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text("No Captures Yet")
                .font(.headline)
            Text("Photos you shoot with PrismCam appear here. Import a .dng file to develop it in the RAW Lab.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button {
                showFileImporter = true
            } label: {
                Label("Import DNG", systemImage: "folder.badge.plus")
                    .fontWeight(.semibold)
            }
            .buttonStyle(.borderedProminent)
            .tint(.yellow)
            .foregroundStyle(.black)
            .disabled(isImporting)
        }
    }

    // MARK: - Toolbar & Selection Bar

    @ToolbarContentBuilder
    private var topBar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Close") { dismiss() }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                showFileImporter = true
            } label: {
                Image(systemName: "folder.badge.plus")
            }
            .accessibilityLabel("Import DNG")
            .disabled(isImporting || isSelecting)

            if !records.isEmpty {
                Button(isSelecting ? "Done" : "Select") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isSelecting.toggle()
                        selection = []
                    }
                }
                .fontWeight(isSelecting ? .semibold : .regular)
            }
        }
    }

    private var selectionTitle: String {
        selection.isEmpty ? "Select Items" : "\(selection.count) Selected"
    }

    private var selectedShareURLs: [URL] {
        chronologicalRecords
            .filter { selection.contains($0.id) }
            .compactMap { GalleryStore.shared.exportedFileURL(for: $0) }
    }

    private var selectionActionBar: some View {
        let shareURLs = selectedShareURLs
        return HStack {
            Button {
                shareItem = ShareSheetItem(urls: shareURLs)
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .disabled(shareURLs.isEmpty)
            .accessibilityLabel("Share")

            Spacer()

            Text(selectionTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)

            Spacer()

            Button(role: .destructive) {
                requestDelete(ids: selection)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .tint(.red)
            .disabled(selection.isEmpty)
            .accessibilityLabel("Delete")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
    }

    // MARK: - Navigation

    @ViewBuilder
    private func destination(for route: GalleryRoute) -> some View {
        switch route {
        case .record(let id):
            DevelopView(
                records: $records,
                initialRecord: records.first(where: { $0.id == id }),
                defaultSettings: defaultSettings
            )
        case .importedDNG(let url):
            DevelopView(
                records: $records,
                initialRecord: nil,
                defaultSettings: defaultSettings,
                importedDNGURL: url
            )
        }
    }

    private func handleTap(on record: CapturedPhotoRecord) {
        if isSelecting {
            if selection.contains(record.id) {
                selection.remove(record.id)
            } else {
                selection.insert(record.id)
            }
        } else {
            openInLab(record)
        }
    }

    private func openInLab(_ record: CapturedPhotoRecord) {
        if isSelecting {
            isSelecting = false
            selection = []
        }
        path.append(.record(record.id))
    }

    // MARK: - Delete

    private var deleteDialogTitle: String {
        pendingDeleteIDs.count == 1 ? "Delete this photo?" : "Delete \(pendingDeleteIDs.count) photos?"
    }

    private func requestDelete(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        pendingDeleteIDs = ids
        showDeleteConfirmation = true
    }

    private func performDelete(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        pendingDeleteIDs = []
        Task {
            let remaining = await Task.detached(priority: .userInitiated) {
                GalleryStore.shared.delete(ids: ids)
            }.value
            withAnimation(.easeInOut(duration: 0.2)) {
                records = remaining
                selection.subtract(ids)
                if remaining.isEmpty {
                    isSelecting = false
                }
            }
        }
    }

    // MARK: - Import

    private func importDNG(from url: URL) {
        isImporting = true
        Task {
            let copied = await Task.detached(priority: .userInitiated) { () -> URL? in
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let fm = FileManager.default
                let dir = fm.temporaryDirectory.appendingPathComponent("ImportedDNG", isDirectory: true)
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let ext = url.pathExtension.isEmpty ? "dng" : url.pathExtension
                let dest = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
                do {
                    try fm.copyItem(at: url, to: dest)
                    return dest
                } catch {
                    return nil
                }
            }.value
            isImporting = false
            if let copied {
                if isSelecting {
                    isSelecting = false
                    selection = []
                }
                path.append(.importedDNG(copied))
            } else {
                showStatus("Could not import that file.")
            }
        }
    }

    private func showStatus(_ message: String) {
        statusMessage = message
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if statusMessage == message {
                statusMessage = nil
            }
        }
    }
}

// MARK: - Tile

private struct GalleryTile: View {
    let record: CapturedPhotoRecord
    let isSelecting: Bool
    let isSelected: Bool

    @State private var image: UIImage?

    /// In-memory cache first (instant, no flicker when lazily re-created while scrolling),
    /// then the asynchronously loaded image if the cache evicted it.
    private var displayedImage: UIImage? {
        GalleryStore.shared.cachedThumbnail(for: record) ?? image
    }

    var body: some View {
        let shown = displayedImage
        Color.white.opacity(0.06)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let shown {
                    Image(uiImage: shown)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                }
            }
            .clipped()
            .overlay(alignment: .topLeading) {
                if record.dngFileName != nil {
                    badge("RAW", color: .white)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if record.hasHDR {
                    badge(String(format: "+%.1f EV", record.peakStopsAboveSDR), color: .yellow)
                }
            }
            .overlay {
                if isSelecting && isSelected {
                    Color.black.opacity(0.35)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(
                            isSelected ? Color.black : Color.white,
                            isSelected ? Color.yellow : Color.clear
                        )
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .padding(5)
                }
            }
            .animation(.easeOut(duration: 0.15), value: shown != nil)
            .task(id: record) {
                let loaded = await GalleryStore.shared.loadThumbnail(for: record)
                if !Task.isCancelled {
                    image = loaded
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3))
            .padding(4)
    }

    private var accessibilityText: String {
        var parts = ["Photo, \(record.date.formatted(date: .abbreviated, time: .shortened))"]
        if record.dngFileName != nil { parts.append("RAW") }
        if record.hasHDR { parts.append(String(format: "HDR plus %.1f EV", record.peakStopsAboveSDR)) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Native Share Sheet

struct ShareSheetItem: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// Wraps `UIActivityViewController` so the exact on-disk files (HEIC/JPEG with gain map, or DNG)
/// are shared without re-encoding, keeping "Save Image" and AirDrop file fidelity.
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
