import SwiftUI

// MARK: - Dock

/// Fixed-height Prism editor dock shared by the camera and the RAW Lab, laid out like the Photos editor:
/// active control (ruler or chips) → circular dial carousel → category tabs.
///
/// Every row has a constant height, so the image above never resizes or moves while controls change.
struct PhotosStyleEditorDock: View {
    /// Total height of the rows in `body`, above the bottom safe area.
    static let height: CGFloat = 198

    @Binding var settings: PrismSettings
    let resolvedMatrices: PrismResolvedMatrices

    @State private var category: EditorCategory = .tone
    /// Last control used in each category, so switching tabs returns to where the user left off.
    @State private var selections: [EditorCategory: EditorControl] = [:]
    @State private var showMatrixImport = false

    private var controls: [EditorControl] {
        category.controls(for: settings)
    }

    /// Falls back to the first dial when the remembered one is hidden (e.g. Compress without Rolloff).
    private var activeControl: EditorControl {
        if let selected = selections[category], controls.contains(selected) {
            return selected
        }
        return controls[0]
    }

    var body: some View {
        VStack(spacing: 0) {
            activeControlRow
                .frame(height: 64)
                .padding(.top, 6)
                .padding(.bottom, 2)
            dialCarousel
                .frame(height: 80)
                .padding(.bottom, 2)
            categoryBar
                .frame(height: 44)
        }
        .frame(maxWidth: .infinity)
        .background(Color.black.ignoresSafeArea(edges: .bottom))
        // The dock is a fixed-size tool palette: larger text would break the constant row heights.
        .dynamicTypeSize(.large)
        .sheet(isPresented: $showMatrixImport) {
            PrismMatrixImportSheet { primaries in
                settings.flight.applyImport(primaries)
            }
        }
    }

    // MARK: - Row 1 — Active control

    @ViewBuilder
    private var activeControlRow: some View {
        let control = activeControl
        if let spec = control.ruler {
            EditorRulerRow(control: control, spec: spec, settings: $settings)
                // A fresh row per parameter: no drag state or tick animation leaks between controls.
                .id(control)
        } else {
            chipRow(control)
        }
    }

    private func chipRow(_ control: EditorControl) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Text(control.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer(minLength: 0)
                chipRowDetail(control)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }
            .lineLimit(1)
            .frame(height: 24)
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(chips(for: control)) { chip in
                        EditorChipButton(chip: chip)
                    }
                }
                .padding(.horizontal, 14)
            }
            .frame(height: 36)
            .id(control)
        }
    }

    @ViewBuilder
    private func chipRowDetail(_ control: EditorControl) -> some View {
        switch control {
        case .primaryPresets:
            let margin = resolvedMatrices.boundaryToeMarginPercent(attenuation: settings.attenuation)
            Text(String(format: "Toe margin %.2f%%", margin))
                .foregroundStyle(margin >= 2.5 ? Color.green : Color.orange)
        case .matrixImport:
            if settings.flight.importedInsetRowMajor != nil {
                Text("Custom 3×3 inset active").foregroundStyle(.yellow)
            } else {
                Text("Using Flight-First Oklab")
            }
        default:
            EmptyView()
        }
    }

    // MARK: - Row 2 — Dial carousel

    private var dialCarousel: some View {
        let active = activeControl
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(controls) { control in
                        EditorDialButton(
                            control: control,
                            progress: control.signedProgress(in: settings),
                            isModified: control.isModified(in: settings),
                            isSelected: control == active
                        ) {
                            selections[category] = control
                            withAnimation(.snappy(duration: 0.3)) {
                                proxy.scrollTo(control, anchor: .center)
                            }
                        }
                        .equatable()
                        .id(control)
                    }
                }
                .padding(.horizontal, 14)
            }
            .onAppear {
                proxy.scrollTo(active, anchor: .center)
            }
        }
        .id(category)
    }

    // MARK: - Row 3 — Category tabs

    private var categoryBar: some View {
        HStack(spacing: 0) {
            ForEach(EditorCategory.allCases) { item in
                let isSelected = item == category
                Button {
                    category = item
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.icon)
                            .font(.system(size: 17, weight: .medium))
                            .frame(height: 20)
                        Text(item.title)
                            .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                    }
                    .foregroundStyle(isSelected ? Color.yellow : Color.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
    }

    // MARK: - Chip Builders

    private func chips(for control: EditorControl) -> [EditorChip] {
        switch control {
        case .tonePresets:
            return [
                tonePresetChip("Recommended", .prismRecommended),
                tonePresetChip("Neutral", .prismNeutralGrade),
            ]
        case .shoulderMode:
            return optionChips(\.shoulderMode, title: \.displayName)
        case .curveMode:
            return optionChips(\.contrastFunction, title: \.displayName)
        case .lensCorrection:
            return toggleChips(\.lensCorrectionEnabled)
        case .highlightRecovery:
            return toggleChips(\.highlightRecoveryEnabled)
        case .primaryPresets:
            return PrismFlightSettings.presets.map { flightChip($0.title, $0.flight) }
        case .authoringGamut:
            return PrismAuthoringGamut.allCases.map { gamut in
                EditorChip(title: gamut.displayName, isActive: settings.flight.gamut == gamut) {
                    guard settings.flight.gamut != gamut else { return }
                    settings.flight.gamut = gamut
                    settings.flight.clearImport()
                }
            }
        case .matrixImport:
            var chips = [
                EditorChip(title: "Paste HLSL / Matrix…", icon: "doc.on.clipboard", isActive: false) {
                    showMatrixImport = true
                }
            ]
            if settings.flight.importedInsetRowMajor != nil {
                let clearChip = EditorChip(title: "Clear Import", icon: "xmark", isActive: false) {
                    settings.flight.clearImport()
                }
                chips.append(clearChip)
            }
            return chips
        default:
            return []
        }
    }

    private func optionChips<Option: CaseIterable & Equatable>(
        _ keyPath: WritableKeyPath<PrismSettings, Option>,
        title: KeyPath<Option, String>
    ) -> [EditorChip] {
        Option.allCases.map { option in
            EditorChip(title: option[keyPath: title], isActive: settings[keyPath: keyPath] == option) {
                settings[keyPath: keyPath] = option
            }
        }
    }

    private func toggleChips(_ keyPath: WritableKeyPath<PrismSettings, Bool>) -> [EditorChip] {
        [("On", true), ("Off", false)].map { title, value in
            EditorChip(title: title, isActive: settings[keyPath: keyPath] == value) {
                settings[keyPath: keyPath] = value
            }
        }
    }

    private func tonePresetChip(_ title: String, _ preset: PrismSettings) -> EditorChip {
        EditorChip(title: title, isActive: settings.matchesToneCurve(of: preset)) {
            settings.applyToneCurve(of: preset)
        }
    }

    private func flightChip(_ title: String, _ preset: PrismFlightSettings) -> EditorChip {
        EditorChip(title: title, isActive: settings.flight == preset) {
            settings.flight = preset
        }
    }
}

// MARK: - Ruler Row

/// Header (name, value, reset) and scrub ruler of one continuous parameter.
private struct EditorRulerRow: View {
    let control: EditorControl
    let spec: EditorRulerSpec
    @Binding var settings: PrismSettings

    /// Value under the needle while a `commitsOnSettle` dial is dragged; nil otherwise.
    @State private var pendingValue: Double?

    var body: some View {
        let value = pendingValue ?? spec.value(in: settings)
        let isModified = spec.isModified(value)
        return VStack(spacing: 2) {
            // Texts may shrink slightly: HDR Peak fits its value, presets, and reset in 390 pt.
            HStack(spacing: 6) {
                Text(control.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(spec.format(value))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isModified ? Color.yellow : Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer(minLength: 0)

                if control == .hdrPeak {
                    hdrPeakPresets
                }
                if pendingValue != nil {
                    Text("Release to apply")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                } else if isModified {
                    resetButton(iconOnly: control == .hdrPeak)
                }
            }
            .frame(height: 24)
            .padding(.horizontal, 14)

            PhotosRulerDial(
                value: Binding(
                    get: { spec.value(in: settings) },
                    set: { spec.set($0, in: &settings) }
                ),
                pendingValue: $pendingValue,
                spec: spec,
                label: control.title
            )
            .frame(height: 38)
        }
    }

    private func resetButton(iconOnly: Bool) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) {
                control.reset(in: &settings)
            }
        } label: {
            Group {
                if iconOnly {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11, weight: .bold))
                } else {
                    Text("Reset")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .foregroundStyle(.yellow)
            .padding(.horizontal, iconOnly ? 5 : 9)
            .frame(height: 22)
            .background(Color.white.opacity(0.12), in: Capsule())
            .contentShape(Rectangle().inset(by: -8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reset \(control.title)")
    }

    private var hdrPeakPresets: some View {
        HStack(spacing: 3) {
            ForEach(PrismSettings.hdrPeakPresets, id: \.title) { preset in
                let isActive = abs(settings.hdrPeakStops - preset.stops) < 0.026
                Button {
                    withAnimation(.snappy(duration: 0.25)) {
                        settings.hdrPeakStops = preset.stops
                    }
                } label: {
                    Text(preset.title)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 4)
                        .frame(height: 22)
                        .foregroundStyle(isActive ? Color.black : Color.white.opacity(0.85))
                        .background(isActive ? Color.yellow : Color.white.opacity(0.12), in: Capsule())
                        .contentShape(Rectangle().inset(by: -4))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("HDR peak \(preset.title)")
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
    }
}

// MARK: - Categories

enum EditorCategory: String, CaseIterable, Identifiable {
    case tone, color, primaries, raw

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tone: return "Tone"
        case .color: return "Color"
        case .primaries: return "Primaries"
        case .raw: return "RAW"
        }
    }

    var icon: String {
        switch self {
        case .tone: return "dial.medium"
        case .color: return "paintpalette"
        case .primaries: return "triangle"
        case .raw: return "camera.aperture"
        }
    }

    /// Dials in display order, most-used first. Every control lives in exactly one tab.
    func controls(for settings: PrismSettings) -> [EditorControl] {
        switch self {
        case .tone:
            var controls: [EditorControl] = [
                .exposure, .hdrPeak, .contrast, .shadowBrightness, .shadowSoftness, .deepShadow,
                .highlightIntensity, .highlightDefinition, .anchorIn, .anchorOut, .whiteClip,
            ]
            if settings.shoulderMode == .cInfinityRolloff {
                controls.append(.compression)
            }
            return controls + [.shoulderMode, .curveMode, .tonePresets]
        case .color:
            return [.temperature, .tint, .saturation, .highlightSaturation, .attenuation]
        case .primaries:
            return [
                .primaryPresets, .authoringGamut, .flightStrength,
                .redAttenuation, .redHue, .greenAttenuation, .greenHue, .blueAttenuation, .blueHue,
                .matrixImport,
            ]
        case .raw:
            return [.lumaNR, .chromaNR, .lensCorrection, .highlightRecovery]
        }
    }
}

// MARK: - Controls

enum EditorControl: String, Identifiable {
    // Tone
    case exposure, hdrPeak, contrast, shadowBrightness, shadowSoftness, deepShadow
    case highlightIntensity, highlightDefinition, anchorIn, anchorOut, whiteClip, compression
    case shoulderMode, curveMode, tonePresets
    // Color
    case temperature, tint, saturation, highlightSaturation, attenuation
    // Primaries
    case primaryPresets, authoringGamut, flightStrength
    case redAttenuation, redHue, greenAttenuation, greenHue, blueAttenuation, blueHue, matrixImport
    // RAW
    case lumaNR, chromaNR, lensCorrection, highlightRecovery

    var id: String { rawValue }

    private var info: (title: String, shortLabel: String, icon: String) {
        switch self {
        case .exposure: return ("Exposure", "Exposure", "plusminus.circle")
        case .hdrPeak: return ("HDR Peak", "HDR Peak", "sparkles")
        case .contrast: return ("Contrast", "Contrast", "circle.lefthalf.filled")
        case .shadowSoftness: return ("Shadow Softness", "Shadow\nSoftness", "circle.dotted")
        case .shadowBrightness: return ("Shadow Brightness", "Shadow\nBrightness", "circle.bottomhalf.filled")
        case .tonePresets: return ("Curve Presets", "Presets", "wand.and.stars")
        case .deepShadow: return ("Deep Shadow", "Deep\nShadow", "moon.fill")
        case .highlightDefinition: return ("Highlight Definition", "Highlight\nDefinition", "sun.haze")
        case .highlightIntensity: return ("Highlight Intensity", "Highlight\nIntensity", "sun.max")
        case .anchorIn: return ("Anchor In", "Anchor In", "arrow.down.to.line")
        case .anchorOut: return ("Anchor Out", "Anchor Out", "arrow.up.to.line")
        case .whiteClip: return ("White Clip", "White Clip", "scissors")
        case .compression: return ("Compression Strength", "Compression", "arrow.down.right.and.arrow.up.left")
        case .shoulderMode:
            return ("Shoulder Curve", "Shoulder\nCurve", "point.topleft.down.to.point.bottomright.curvepath")
        case .curveMode: return ("Contrast Mode", "Contrast\nMode", "function")
        case .saturation: return ("Saturation", "Saturation", "drop.halffull")
        case .highlightSaturation: return ("Highlight Saturation", "Highlight\nSaturation", "drop.fill")
        case .attenuation: return ("Attenuation", "Attenuation", "camera.filters")
        case .temperature: return ("Temperature", "Temperature", "thermometer.medium")
        case .tint: return ("Tint", "Tint", "eyedropper")
        case .primaryPresets: return ("Primary Presets", "Presets", "wand.and.stars")
        case .authoringGamut: return ("Authoring Gamut", "Authoring\nGamut", "triangle.inset.filled")
        case .flightStrength: return ("Master Strength", "Master\nStrength", "slider.horizontal.3")
        case .redAttenuation: return ("Red Attenuation", "Red\nAttenuation", "r.circle")
        case .redHue: return ("Red Hue Drift", "Red\nHue", "angle")
        case .greenAttenuation: return ("Green Attenuation", "Green\nAttenuation", "g.circle")
        case .greenHue: return ("Green Hue Drift", "Green\nHue", "angle")
        case .blueAttenuation: return ("Blue Attenuation", "Blue\nAttenuation", "b.circle")
        case .blueHue: return ("Blue Hue Drift", "Blue\nHue", "angle")
        case .matrixImport: return ("Import Prism Primaries", "Import\nMatrix", "doc.on.clipboard")
        case .lumaNR: return ("Luminance NR", "Luminance\nNR", "circle.grid.3x3")
        case .chromaNR: return ("Chroma NR", "Chroma\nNR", "circle.hexagongrid")
        case .lensCorrection: return ("Lens Correction", "Lens\nCorrection", "camera.aperture")
        case .highlightRecovery: return ("Highlight Recovery", "Highlight\nRecovery", "sun.max.fill")
        }
    }

    var title: String { info.title }
    var shortLabel: String { info.shortLabel }
    var icon: String { info.icon }

    /// Icon tint for the per-primary dials; everything else is white.
    var iconColor: Color {
        switch self {
        case .redAttenuation, .redHue: return Color(red: 1.0, green: 0.45, blue: 0.4)
        case .greenAttenuation, .greenHue: return Color(red: 0.45, green: 0.9, blue: 0.5)
        case .blueAttenuation, .blueHue: return Color(red: 0.5, green: 0.7, blue: 1.0)
        default: return .white
        }
    }

    /// Ruler description for continuous parameters; nil for presets, options, and toggles.
    var ruler: EditorRulerSpec? {
        switch self {
        case .exposure:
            return .init(\.exposureEV, -3...3, tick: 0.1, major: 5, step: 0.05) { String(format: "%+.2f EV", $0) }
        case .hdrPeak:
            return .init(\.hdrPeakStops, 0...4, tick: 0.1, major: 5, step: 0.05) { String(format: "+%.2f EV", $0) }
        case .contrast:
            return .init(\.contrast, 0.5...1.6, tick: 0.02, major: 5, step: 0.005) { String(format: "%.3f", $0) }
        case .shadowSoftness:
            return .init(\.shadowSoftness, 0.1...2.0, tick: 0.025, major: 10, step: 0.01) { String(format: "%.2f", $0) }
        case .shadowBrightness:
            return .init(\.shadowBrightness, 0.2...1.8, tick: 0.025, major: 10, step: 0.01) {
                String(format: "%.2f", $0)
            }
        case .deepShadow:
            return .init(\.deepShadowSlider, 0...1, tick: 0.02, major: 5, step: 0.01) { String(format: "%.2f", $0) }
        case .highlightDefinition:
            return .init(\.highlightDefinition, 0.2...2.0, tick: 0.025, major: 10, step: 0.01) {
                String(format: "%.2f", $0)
            }
        case .highlightIntensity:
            return .init(\.highlightIntensity, 0.2...1.8, tick: 0.025, major: 10, step: 0.01) {
                String(format: "%.2f", $0)
            }
        case .anchorIn:
            return .init(\.anchorIn, 0.05...0.5, tick: 0.005, major: 10, step: 0.001) { String(format: "%.3f", $0) }
        case .anchorOut:
            return .init(\.anchorOut, 0.05...0.5, tick: 0.005, major: 10, step: 0.001) { String(format: "%.3f", $0) }
        case .whiteClip:
            return .init(\.whiteClip, 4...200, tick: 4, major: 5, step: 1) { String(format: "%.0f", $0) }
        case .compression:
            return .init(\.compressionStrength, 1...10, tick: 0.2, major: 5, step: 0.05) { String(format: "%.2f", $0) }
        case .saturation:
            return .init(\.saturation, 0...1.8, tick: 0.025, major: 10, step: 0.01) { String(format: "%.2f", $0) }
        case .highlightSaturation:
            return .init(\.highlightSaturation, 0...1.8, tick: 0.025, major: 10, step: 0.01) {
                String(format: "%.2f", $0)
            }
        case .attenuation:
            return .init(\.attenuation, 0...1, tick: 0.02, major: 5, step: 0.01) { String(format: "%.2f", $0) }
        case .temperature:
            return .init(\.whiteBalanceTempOffset, -2500...2500, tick: 100, major: 5, step: 25) {
                String(format: "%+.0f K", $0)
            }
        case .tint:
            return .init(\.whiteBalanceTintOffset, -60...60, tick: 2, major: 5, step: 1) { String(format: "%+.0f", $0) }
        case .lumaNR:
            return .noiseReduction(\.luminanceNoiseReduction)
        case .chromaNR:
            return .noiseReduction(\.colorNoiseReduction)
        case .flightStrength:
            return .init(flight: \.strength, 0...1.5, tick: 0.025, major: 10, step: 0.01, clearsImport: false) {
                String(format: "%.2f", $0)
            }
        case .redAttenuation:
            return .attenuation(\.rAtten)
        case .greenAttenuation:
            return .attenuation(\.gAtten)
        case .blueAttenuation:
            return .attenuation(\.bAtten)
        case .redHue:
            return .hueDrift(\.rHue)
        case .greenHue:
            return .hueDrift(\.gHue)
        case .blueHue:
            return .hueDrift(\.bHue)
        default:
            return nil
        }
    }

    func isModified(in settings: PrismSettings) -> Bool {
        let base = PrismSettings.prismRecommended
        if let ruler {
            return ruler.isModified(ruler.value(in: settings))
        }
        switch self {
        case .tonePresets: return !settings.matchesToneCurve(of: base)
        case .shoulderMode: return settings.shoulderMode != base.shoulderMode
        case .curveMode: return settings.contrastFunction != base.contrastFunction
        case .primaryPresets: return settings.flight != base.flight
        case .authoringGamut: return settings.flight.gamut != base.flight.gamut
        case .matrixImport: return settings.flight.importedInsetRowMajor != nil
        case .lensCorrection: return settings.lensCorrectionEnabled != base.lensCorrectionEnabled
        case .highlightRecovery: return settings.highlightRecoveryEnabled != base.highlightRecoveryEnabled
        default: return false
        }
    }

    /// Position relative to the default: -1 (range minimum) … 0 (default) … +1 (range maximum).
    /// Discrete controls have no magnitude, so a modified one reports a full ring.
    func signedProgress(in settings: PrismSettings) -> Double {
        guard isModified(in: settings) else { return 0 }
        guard let ruler else { return 1 }
        let delta = ruler.value(in: settings) - ruler.defaultValue
        let span =
            delta > 0
            ? ruler.range.upperBound - ruler.defaultValue
            : ruler.defaultValue - ruler.range.lowerBound
        return span > 0 ? max(-1, min(1, delta / span)) : 0
    }

    func reset(in settings: inout PrismSettings) {
        if let ruler {
            ruler.set(ruler.defaultValue, in: &settings)
        }
    }
}

// MARK: - Chips

private struct EditorChip: Identifiable {
    let title: String
    var icon: String?
    let isActive: Bool
    let action: () -> Void

    var id: String { title }
}

private struct EditorChipButton: View {
    let chip: EditorChip

    var body: some View {
        Button(action: chip.action) {
            HStack(spacing: 5) {
                if let icon = chip.icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(chip.title)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .buttonStyle(PrismChipStyle(isActive: chip.isActive))
        .accessibilityAddTraits(chip.isActive ? .isSelected : [])
    }
}

/// Preset / option capsule.
private struct PrismChipStyle: ButtonStyle {
    let isActive: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .foregroundStyle(isActive ? Color.black : Color.white.opacity(0.9))
            .background(isActive ? Color.yellow : Color.white.opacity(0.12), in: Capsule())
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle().inset(by: -3))
    }
}

// MARK: - Matrix Import

/// Text entry for the Prism Primary Tool's HLSL (low, mid, and high insets) or a single 3×3 inset matrix.
private struct PrismMatrixImportSheet: View {
    let onApply: (PrismImportedPrimaries) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var showParseError = false

    private var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(
                    """
                    Paste HLSL from the Prism Primary Tool to import its low, mid, and high insets, or a \
                    single 3×3 matrix as 9 row-major numbers.
                    """
                )
                .font(.footnote)
                .foregroundStyle(.secondary)

                TextEditor(text: $text)
                    .font(.caption.monospaced())
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("Matrix text")

                HStack {
                    PasteButton(payloadType: String.self) { strings in
                        guard let pasted = strings.first else { return }
                        Task { @MainActor in text = pasted }
                    }
                    .tint(.gray)

                    if showParseError {
                        Text("Could not find valid, invertible 3×3 matrices.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .padding(16)
            .navigationTitle("Import Primaries")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        if let primaries = PrismPrimaryAuthoring.parseImportedPrimaries(from: text) {
                            onApply(primaries)
                            dismiss()
                        } else {
                            showParseError = true
                        }
                    }
                    .disabled(isEmpty)
                }
            }
            .onChange(of: text) { _, _ in showParseError = false }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}
