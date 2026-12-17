import SwiftUI

public struct PrismControlsSheet: View {
    @Binding public var settings: PrismSettings
    public let resolvedMatrices: PrismResolvedMatrices

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: ControlTab = .outputHDR
    @State private var importText: String = ""
    @State private var importStatus: String?

    private enum ControlTab: String, CaseIterable, Identifiable {
        case outputHDR = "HDR & SDR"
        case primaries = "Primaries"
        case grading = "Tone"
        case raw = "RAW"
        var id: String { rawValue }
    }

    public init(settings: Binding<PrismSettings>, resolvedMatrices: PrismResolvedMatrices) {
        self._settings = settings
        self.resolvedMatrices = resolvedMatrices
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Section", selection: $selectedTab) {
                    ForEach(ControlTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 8)

                Form {
                    switch selectedTab {
                    case .outputHDR: outputHDRSection
                    case .primaries: primariesSection
                    case .grading: gradingSection
                    case .raw: rawSection
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Prism v1.0.0")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Reset All") {
                        settings = .prismRecommended
                    }
                    .font(.subheadline)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    // MARK: - Tab 1: Output, HDR Headroom & Pure Gamma 2.2 SDR

    @ViewBuilder
    private var outputHDRSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("HDR Peak Headroom")
                    Spacer()
                    Text(String(format: "+%.2f EV (%.2f× SDR)", settings.hdrPeakStops, settings.hdrPeakLinear))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.yellow)
                }
                Slider(value: $settings.hdrPeakStops, in: 0.0...3.0, step: 0.05)
                    .tint(.yellow)

                HStack(spacing: 6) {
                    headroomPreset("SDR", 0.0)
                    headroomPreset("+0.75", 0.75)
                    headroomPreset("+1.25", 1.25)
                    headroomPreset("+1.75", 1.75)
                    headroomPreset("+2.5", 2.5)
                }
            }
        } header: {
            Text("Restrained HDR Headroom")
        } footer: {
            Text("Diffuse white stays anchored to SDR 1.0 (0.18 middle gray) so photos blend naturally with SDR UI instead of glowing like stock iPhone HDR. Only specular highlights extend smoothly up to this peak.")
        }

        Section {
            Picker("SDR Transfer", selection: $settings.sdrTransferFunction) {
                ForEach(SDRTransferFunction.allCases) { tf in
                    Text(tf.displayName).tag(tf)
                }
            }

            Picker("Export Format", selection: $settings.exportFormat) {
                ForEach(ExportContainerFormat.allCases) { fmt in
                    Text(fmt.displayName).tag(fmt)
                }
            }

            Toggle("Save Original DNG to Photos", isOn: $settings.saveRawDNGToPhotos)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Compression Quality")
                    Spacer()
                    Text("\(Int(round(settings.compressionQuality * 100)))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $settings.compressionQuality, in: 0.75...1.0, step: 0.01)
            }
        } header: {
            Text("SDR Compatibility & Export")
        } footer: {
            Text(settings.sdrTransferFunction.subtitle)
        }

        Section("Gamut Conditioning & Targets") {
            Picker("Input Gamut", selection: $settings.inputGamutMode) {
                ForEach(PrismInputGamutMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            Picker("SDR Output Gamut", selection: $settings.sdrOutputGamut) {
                ForEach(PrismGamutTarget.allCases) { g in
                    Text(g.displayName).tag(g)
                }
            }
            Picker("HDR Output Gamut", selection: $settings.hdrOutputGamut) {
                ForEach(PrismGamutTarget.allCases) { g in
                    Text(g.displayName).tag(g)
                }
            }
            Toggle("Gamut Expansion Guard", isOn: $settings.gamutExpansionGuard)
        }
    }

    private func headroomPreset(_ title: String, _ stops: Float) -> some View {
        let active = abs(settings.hdrPeakStops - stops) < 0.03
        return Button(title) {
            settings.hdrPeakStops = stops
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(active ? Color.yellow : Color.secondary.opacity(0.2), in: Capsule())
        .foregroundStyle(active ? .black : .primary)
        .buttonStyle(.plain)
    }

    // MARK: - Tab 2: Primary Authoring (Flight-First Oklab + HLSL Import)

    @ViewBuilder
    private var primariesSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    flightPresetButton("Prism Default", .prismDefault)
                    flightPresetButton("Wide P3 Filmic", .wideP3Filmic)
                    flightPresetButton("Abney Neutral", .abneyNeutral)
                    flightPresetButton("Warm Fire", .warmFire)
                    flightPresetButton("Cool Cinema", .coolCinema)
                    flightPresetButton("Neutral", .neutralNoInset)
                }
                .padding(.vertical, 2)
            }

            HStack {
                Text("Boundary Toe Margin")
                Spacer()
                Text(String(format: "%.2f%%", resolvedMatrices.boundaryToeMarginPercent))
                    .font(.caption.monospacedDigit().bold())
                    .foregroundStyle(resolvedMatrices.boundaryToeMarginPercent >= 2.5 ? .green : .orange)
            }
        } header: {
            Text("Primary Presets")
        }

        Section("Flight-First Oklab") {
            Picker("Authoring Gamut", selection: $settings.flight.gamut) {
                ForEach(PrismAuthoringGamut.allCases) { g in
                    Text(g.displayName).tag(g)
                }
            }
            .onChange(of: settings.flight.gamut) { _, _ in
                settings.flight.importedInsetRowMajor = nil
            }

            HStack(spacing: 8) {
                attenButton("Low", r: 35, g: 45, b: 38)
                attenButton("Medium", r: 57, g: 72, b: 60)
                attenButton("High", r: 75, g: 85, b: 78)
            }

            doubleSlider("Master Strength", value: $settings.flight.strength, range: 0...1.5, format: "%.2f")
            doubleSlider("Red Attenuation", value: $settings.flight.rAtten, range: 0...95, format: "%.0f%%", clearImport: true)
            doubleSlider("Red Hue Drift", value: $settings.flight.rHue, range: -25...25, format: "%+.1f°", clearImport: true)
            doubleSlider("Green Attenuation", value: $settings.flight.gAtten, range: 0...95, format: "%.0f%%", clearImport: true)
            doubleSlider("Green Hue Drift", value: $settings.flight.gHue, range: -25...25, format: "%+.1f°", clearImport: true)
            doubleSlider("Blue Attenuation", value: $settings.flight.bAtten, range: 0...95, format: "%.0f%%", clearImport: true)
            doubleSlider("Blue Hue Drift", value: $settings.flight.bHue, range: -25...25, format: "%+.1f°", clearImport: true)
        }

        Section {
            TextField("Paste 9 numbers or Copy HLSL from Prism Tool…", text: $importText, axis: .vertical)
                .font(.caption.monospaced())
                .lineLimit(3...6)
            HStack {
                Button("Apply Inset Matrix") {
                    if let parsed = PrismPrimaryAuthoring.parseInsetMatrix(from: importText) {
                        settings.flight.importedInsetRowMajor = parsed
                        importStatus = "Custom 3×3 inset matrix active."
                    } else {
                        importStatus = "Could not parse a valid invertible 3×3 matrix."
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.yellow)
                .foregroundStyle(.black)

                if settings.flight.importedInsetRowMajor != nil {
                    Button("Clear", role: .destructive) {
                        settings.flight.importedInsetRowMajor = nil
                        importText = ""
                        importStatus = "Returned to Flight-First Oklab."
                    }
                    .buttonStyle(.bordered)
                }
            }
            if let status = importStatus {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Import from Prism Primary Tool")
        }
    }

    private func flightPresetButton(_ title: String, _ preset: PrismFlightSettings) -> some View {
        let active = settings.flight == preset
        return Button(title) {
            settings.flight = preset
            importStatus = nil
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(active ? Color.yellow : Color.secondary.opacity(0.2), in: Capsule())
        .foregroundStyle(active ? .black : .primary)
        .buttonStyle(.plain)
    }

    private func attenButton(_ title: String, r: Double, g: Double, b: Double) -> some View {
        let active = settings.flight.importedInsetRowMajor == nil &&
            settings.flight.rAtten == r && settings.flight.gAtten == g && settings.flight.bAtten == b
        return Button(title) {
            settings.flight.importedInsetRowMajor = nil
            settings.flight.rAtten = r
            settings.flight.gAtten = g
            settings.flight.bAtten = b
        }
        .font(.caption2.weight(.semibold))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(active ? Color.yellow : Color.secondary.opacity(0.2), in: Capsule())
        .foregroundStyle(active ? .black : .primary)
        .buttonStyle(.plain)
    }

    // MARK: - Tab 3: Tone, Shoulder & Chroma Grading

    @ViewBuilder
    private var gradingSection: some View {
        Section {
            HStack(spacing: 10) {
                Button("Prism Recommended") {
                    let rec = PrismSettings.prismRecommended
                    settings.contrastFunction = rec.contrastFunction
                    settings.anchorIn = rec.anchorIn
                    settings.anchorOut = rec.anchorOut
                    settings.contrast = rec.contrast
                    settings.deepShadowSlider = rec.deepShadowSlider
                    settings.highlightDefinition = rec.highlightDefinition
                    settings.shadowSoftness = rec.shadowSoftness
                    settings.highlightIntensity = rec.highlightIntensity
                    settings.shadowBrightness = rec.shadowBrightness
                    settings.saturation = rec.saturation
                    settings.highlightSaturation = rec.highlightSaturation
                    settings.blowout = rec.blowout
                }
                .buttonStyle(.borderedProminent)
                .tint(.yellow)
                .foregroundStyle(.black)

                Button("Neutral Grade") {
                    let neu = PrismSettings.prismNeutralGrade
                    settings.contrastFunction = neu.contrastFunction
                    settings.anchorIn = neu.anchorIn
                    settings.anchorOut = neu.anchorOut
                    settings.contrast = neu.contrast
                    settings.deepShadowSlider = neu.deepShadowSlider
                    settings.highlightDefinition = neu.highlightDefinition
                    settings.shadowSoftness = neu.shadowSoftness
                    settings.highlightIntensity = neu.highlightIntensity
                    settings.shadowBrightness = neu.shadowBrightness
                    settings.saturation = neu.saturation
                    settings.highlightSaturation = neu.highlightSaturation
                    settings.blowout = neu.blowout
                }
                .buttonStyle(.bordered)
            }
        } header: {
            Text("Curve Presets")
        }

        Section("Exposure & Shoulder") {
            floatSlider("Prism Exposure", value: $settings.exposureEV, range: -3.0...3.0, format: "%+.2f EV")
            Picker("Shoulder Curve", selection: $settings.shoulderMode) {
                ForEach(PrismShoulderMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            if settings.shoulderMode == .cInfinityRolloff {
                floatSlider("Compression Strength", value: $settings.compressionStrength, range: 1.0...10.0, format: "%.2f")
            }
            floatSlider("White Clip", value: $settings.whiteClip, range: 4.0...200.0, format: "%.0f")
        }

        Section("Tonal Grading") {
            Picker("Contrast Mode", selection: $settings.contrastFunction) {
                ForEach(PrismContrastFunction.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            floatSlider("Anchor In", value: $settings.anchorIn, range: 0.05...0.5, format: "%.3f")
            floatSlider("Anchor Out", value: $settings.anchorOut, range: 0.05...0.5, format: "%.3f")
            floatSlider("Contrast", value: $settings.contrast, range: 0.5...1.6, format: "%.3f")
            floatSlider("Shadow Softness", value: $settings.shadowSoftness, range: 0.1...2.0, format: "%.2f")
            floatSlider("Shadow Brightness", value: $settings.shadowBrightness, range: 0.2...1.8, format: "%.2f")
            floatSlider("Deep Shadow", value: $settings.deepShadowSlider, range: 0.0...1.0, format: "%.2f")
            floatSlider("Highlight Definition", value: $settings.highlightDefinition, range: 0.2...2.0, format: "%.2f")
            floatSlider("Highlight Intensity", value: $settings.highlightIntensity, range: 0.2...1.8, format: "%.2f")
        }

        Section("Chroma Grading") {
            floatSlider("Saturation", value: $settings.saturation, range: 0.0...1.8, format: "%.2f")
            floatSlider("Highlight Saturation", value: $settings.highlightSaturation, range: 0.0...1.8, format: "%.2f")
            floatSlider("Blowout / Dechroma", value: $settings.blowout, range: 0.0...1.0, format: "%.2f")
        }
    }

    // MARK: - Tab 4: RAW Sensor Demosaic

    @ViewBuilder
    private var rawSection: some View {
        Section {
            Picker("Capture Source", selection: $settings.captureMode) {
                ForEach(RAWCaptureMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            Toggle("Optical Lens Correction", isOn: $settings.lensCorrectionEnabled)
            Toggle("RAW Highlight Recovery", isOn: $settings.highlightRecoveryEnabled)
            floatSlider("Luminance NR", value: $settings.luminanceNoiseReduction, range: 0...1, format: "%.2f")
            floatSlider("Chroma NR", value: $settings.colorNoiseReduction, range: 0...1, format: "%.2f")
        } header: {
            Text("Linear Demosaic (Zero Apple Tone Curve)")
        } footer: {
            Text("Apple's global tone boost, local tone mapping, gamut mapping, sharpening, and local contrast are always locked to 0 so Prism receives clean linear sensor light.")
        }

        Section("White Balance Trim (Relative to As-Shot)") {
            floatSlider("Temp Offset", value: $settings.whiteBalanceTempOffset, range: -2500...2500, format: "%+.0f K")
            floatSlider("Tint Offset", value: $settings.whiteBalanceTintOffset, range: -60...60, format: "%+.0f")
        }
    }

    // MARK: - Slider Helpers

    private func floatSlider(_ title: String, value: Binding<Float>, range: ClosedRange<Float>, format: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: { value.wrappedValue = Float($0) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound)
            )
            .tint(.yellow)
        }
    }

    private func doubleSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String, clearImport: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .tint(.yellow)
                .onChange(of: value.wrappedValue) { _, _ in
                    if clearImport {
                        settings.flight.importedInsetRowMajor = nil
                    }
                }
        }
    }
}
