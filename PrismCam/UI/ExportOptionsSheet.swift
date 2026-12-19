import SwiftUI

/// Output preferences for the RAW Lab. They never change the grade, so they live behind
/// "Export Settings…" instead of in the editing dock.
struct ExportOptionsSheet: View {
    @Binding var settings: PrismSettings

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                ExportOptionsSections(settings: $settings)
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
}

/// Export form sections shared by the RAW Lab sheet and the camera's Prism controls.
struct ExportOptionsSections: View {
    @Binding var settings: PrismSettings

    var body: some View {
        Section {
            Picker("Export Format", selection: $settings.exportFormat) {
                ForEach(ExportContainerFormat.allCases) { format in
                    Text(format.displayName).tag(format)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Quality")
                    Spacer()
                    Text("\(Int(round(settings.compressionQuality * 100)))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)
                Slider(value: $settings.compressionQuality, in: 0.75...1.0, step: 0.01) {
                    Text("Quality")
                }
                .tint(.yellow)
            }
            Toggle("Save Original DNG to Photos", isOn: $settings.saveRawDNGToPhotos)
        } header: {
            Text("Export")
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
            .disabled(!settings.exportFormat.includesHDRGainMap)
        }
    }
}
