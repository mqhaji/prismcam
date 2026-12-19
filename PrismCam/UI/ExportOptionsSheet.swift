import SwiftUI

/// Output preferences shared by the camera and the RAW Lab. They never change the grade, so they live
/// behind "Export Settings…" instead of in the editing dock.
struct ExportOptionsSheet: View {
    @Binding var settings: PrismSettings

    @Environment(\.dismiss) private var dismiss

    /// Whole percents, without the tick marks a stepped slider would draw.
    private var quality: Binding<Float> {
        Binding(
            get: { settings.compressionQuality },
            set: { settings.compressionQuality = ($0 * 100).rounded() / 100 }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                optionSections
            }
            .navigationTitle("Export Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var optionSections: some View {
        Section {
            formatPicker("HDR Format", selection: $settings.hdrExportFormat)
            formatPicker("SDR Format", selection: $settings.sdrExportFormat)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Quality")
                    Spacer()
                    Text("\(Int(round(settings.compressionQuality * 100)))%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)
                Slider(value: quality, in: 0.75...1.0) {
                    Text("Quality")
                }
                .tint(.yellow)
            }
            Toggle("Save Original DNG to Photos", isOn: $settings.saveRawDNGToPhotos)
        } header: {
            Text("File")
        }

        Section {
            Picker("SDR Transfer", selection: $settings.sdrTransferFunction) {
                ForEach(SDRTransferFunction.allCases) { transfer in
                    Text(transfer.displayName).tag(transfer)
                }
            }
        } header: {
            Text("SDR Compatibility")
        } footer: {
            Text(settings.sdrTransferFunction.subtitle)
        }

        Section("Output Gamut") {
            Picker("SDR Output Gamut", selection: $settings.sdrOutputGamut) {
                ForEach(PrismGamutTarget.allCases) { gamut in
                    Text(gamut.displayName).tag(gamut)
                }
            }
            Picker("HDR Output Gamut", selection: $settings.hdrOutputGamut) {
                ForEach(PrismGamutTarget.allCases) { gamut in
                    Text(gamut.displayName).tag(gamut)
                }
            }
        }
    }

    private func formatPicker(_ title: String, selection: Binding<ExportFileFormat>) -> some View {
        Picker(title, selection: selection) {
            ForEach(ExportFileFormat.allCases) { format in
                Text(format.displayName).tag(format)
            }
        }
    }
}
