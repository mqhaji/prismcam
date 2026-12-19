import SwiftUI
import UIKit

// MARK: - Dock

/// Fixed-height editor dock for the RAW Lab, laid out like the Photos editor:
/// active control (ruler or chips) → circular dial carousel → category tabs.
///
/// Every row has a constant height, so the photo above never resizes or moves while controls change.
struct PhotosStyleEditorDock: View {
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
                .padding(.top, 10)
                .padding(.bottom, 6)
            dialCarousel
                .frame(height: 76)
                .padding(.bottom, 4)
            categoryBar
                .frame(height: 44)
        }
        .frame(maxWidth: .infinity)
        .background(Color.black.ignoresSafeArea(edges: .bottom))
        // The dock is a fixed-size tool palette: larger text would break the constant row heights.
        .dynamicTypeSize(.large)
        .sheet(isPresented: $showMatrixImport) {
            PrismMatrixImportSheet { matrix in
                settings.flight.importedInsetRowMajor = matrix
            }
        }
    }

    // MARK: Row 1 — Active control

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
            let margin = resolvedMatrices.boundaryToeMarginPercent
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

    // MARK: Row 2 — Dial carousel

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

    // MARK: Row 3 — Category tabs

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

    // MARK: Chips

    private func chips(for control: EditorControl) -> [EditorChip] {
        switch control {
        case .tonePresets:
            return [
                tonePresetChip("Recommended", .prismRecommended),
                tonePresetChip("Neutral", .prismNeutralGrade)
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
            return [
                flightChip("Prism Default", .prismDefault),
                flightChip("Wide P3 Filmic", .wideP3Filmic),
                flightChip("Abney Neutral", .abneyNeutral),
                flightChip("Warm Fire", .warmFire),
                flightChip("Cool Cinema", .coolCinema),
                flightChip("Neutral", .neutralNoInset)
            ]
        case .authoringGamut:
            return PrismAuthoringGamut.allCases.map { gamut in
                EditorChip(title: gamut.displayName, isActive: settings.flight.gamut == gamut) {
                    guard settings.flight.gamut != gamut else { return }
                    settings.flight.gamut = gamut
                    settings.flight.importedInsetRowMajor = nil
                }
            }
        case .matrixImport:
            var chips = [
                EditorChip(title: "Paste HLSL / Matrix…", icon: "doc.on.clipboard", isActive: false) {
                    showMatrixImport = true
                }
            ]
            if settings.flight.importedInsetRowMajor != nil {
                chips.append(EditorChip(title: "Clear Import", icon: "xmark", isActive: false) {
                    settings.flight.importedInsetRowMajor = nil
                })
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
            ForEach(Self.hdrPeakStops, id: \.title) { preset in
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

    private static let hdrPeakStops: [(title: String, stops: Float)] = [
        ("SDR", 0.0), ("+1.25", 1.25), ("+2.0", 2.0), ("+2.3 (1k)", 2.3), ("+3.0", 3.0)
    ]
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
                .highlightIntensity, .highlightDefinition, .anchorIn, .anchorOut, .whiteClip
            ]
            if settings.shoulderMode == .cInfinityRolloff {
                controls.append(.compression)
            }
            return controls + [.shoulderMode, .curveMode, .tonePresets]
        case .color:
            return [.temperature, .tint, .saturation, .highlightSaturation, .blowout]
        case .primaries:
            return [
                .primaryPresets, .authoringGamut, .flightStrength,
                .redAttenuation, .redHue, .greenAttenuation, .greenHue, .blueAttenuation, .blueHue,
                .matrixImport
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
    case temperature, tint, saturation, highlightSaturation, blowout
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
        case .shadowSoftness: return ("Shadow Softness", "Shad Soft", "circle.dotted")
        case .shadowBrightness: return ("Shadow Brightness", "Shad Brit", "circle.bottomhalf.filled")
        case .tonePresets: return ("Curve Presets", "Presets", "wand.and.stars")
        case .deepShadow: return ("Deep Shadow", "Deep Shad", "moon.fill")
        case .highlightDefinition: return ("Highlight Definition", "Hi Def", "sun.haze")
        case .highlightIntensity: return ("Highlight Intensity", "Hi Int", "sun.max")
        case .anchorIn: return ("Anchor In", "Anchor In", "arrow.down.to.line")
        case .anchorOut: return ("Anchor Out", "Anchor Out", "arrow.up.to.line")
        case .whiteClip: return ("White Clip", "White Clip", "scissors")
        case .compression: return ("Compression Strength", "Compress", "arrow.down.right.and.arrow.up.left")
        case .shoulderMode: return ("Shoulder Curve", "Shoulder", "point.topleft.down.to.point.bottomright.curvepath")
        case .curveMode: return ("Contrast Mode", "Curve Mode", "function")
        case .saturation: return ("Saturation", "Sat", "drop.halffull")
        case .highlightSaturation: return ("Highlight Saturation", "Hi Sat", "drop.fill")
        case .blowout: return ("Blowout / Dechroma", "Blowout", "flame")
        case .temperature: return ("Temp Offset", "Temp", "thermometer.medium")
        case .tint: return ("Tint Offset", "Tint", "eyedropper")
        case .primaryPresets: return ("Primary Presets", "Presets", "wand.and.stars")
        case .authoringGamut: return ("Authoring Gamut", "Gamut", "triangle.inset.filled")
        case .flightStrength: return ("Master Strength", "Strength", "slider.horizontal.3")
        case .redAttenuation: return ("Red Attenuation", "R Atten", "r.circle")
        case .redHue: return ("Red Hue Drift", "R Hue", "angle")
        case .greenAttenuation: return ("Green Attenuation", "G Atten", "g.circle")
        case .greenHue: return ("Green Hue Drift", "G Hue", "angle")
        case .blueAttenuation: return ("Blue Attenuation", "B Atten", "b.circle")
        case .blueHue: return ("Blue Hue Drift", "B Hue", "angle")
        case .matrixImport: return ("Import Prism Primaries", "Import", "doc.on.clipboard")
        case .lumaNR: return ("Luminance NR", "Luma NR", "circle.grid.3x3")
        case .chromaNR: return ("Chroma NR", "Chroma NR", "circle.hexagongrid")
        case .lensCorrection: return ("Optical Lens Correction", "Lens Fix", "camera.aperture")
        case .highlightRecovery: return ("RAW Highlight Recovery", "Hi Recov", "sun.max.fill")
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
            return .init(\.shadowBrightness, 0.2...1.8, tick: 0.025, major: 10, step: 0.01) { String(format: "%.2f", $0) }
        case .deepShadow:
            return .init(\.deepShadowSlider, 0...1, tick: 0.02, major: 5, step: 0.01) { String(format: "%.2f", $0) }
        case .highlightDefinition:
            return .init(\.highlightDefinition, 0.2...2.0, tick: 0.025, major: 10, step: 0.01) { String(format: "%.2f", $0) }
        case .highlightIntensity:
            return .init(\.highlightIntensity, 0.2...1.8, tick: 0.025, major: 10, step: 0.01) { String(format: "%.2f", $0) }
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
            return .init(\.highlightSaturation, 0...1.8, tick: 0.025, major: 10, step: 0.01) { String(format: "%.2f", $0) }
        case .blowout:
            return .init(\.blowout, 0...1, tick: 0.02, major: 5, step: 0.01) { String(format: "%.2f", $0) }
        case .temperature:
            return .init(\.whiteBalanceTempOffset, -2500...2500, tick: 100, major: 5, step: 25) { String(format: "%+.0f K", $0) }
        case .tint:
            return .init(\.whiteBalanceTintOffset, -60...60, tick: 2, major: 5, step: 1) { String(format: "%+.0f", $0) }
        case .lumaNR:
            return .init(\.luminanceNoiseReduction, 0...1, tick: 0.02, major: 5, step: 0.01, commitsOnSettle: true) { String(format: "%.2f", $0) }
        case .chromaNR:
            return .init(\.colorNoiseReduction, 0...1, tick: 0.02, major: 5, step: 0.01, commitsOnSettle: true) { String(format: "%.2f", $0) }
        case .flightStrength:
            return .init(flight: \.strength, 0...1.5, tick: 0.025, major: 10, step: 0.01, clearsImport: false) { String(format: "%.2f", $0) }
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
        let span = delta > 0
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

// MARK: - Ruler Spec

/// Range, tick layout, quantization, and storage of one continuous parameter.
/// Defaults always come from `PrismSettings.prismRecommended`, the single source of truth.
struct EditorRulerSpec {
    private enum Storage {
        case float(WritableKeyPath<PrismSettings, Float>)
        case flight(WritableKeyPath<PrismFlightSettings, Double>, clearsImport: Bool)
    }

    let range: ClosedRange<Double>
    /// Value distance between two neighbouring ticks.
    let tick: Double
    /// Every n-th tick is a major tick.
    let majorEvery: Int
    let step: Double
    let defaultValue: Double
    /// True for sensor-stage parameters that need a new RAW demosaic: the dial previews the number
    /// while dragging and writes the setting once, on release.
    let commitsOnSettle: Bool
    let format: (Double) -> String
    private let storage: Storage

    init(
        _ keyPath: WritableKeyPath<PrismSettings, Float>,
        _ range: ClosedRange<Double>,
        tick: Double,
        major: Int,
        step: Double,
        commitsOnSettle: Bool = false,
        format: @escaping (Double) -> String
    ) {
        self.storage = .float(keyPath)
        self.range = range
        self.tick = tick
        self.majorEvery = major
        self.step = step
        self.defaultValue = Double(PrismSettings.prismRecommended[keyPath: keyPath])
        self.commitsOnSettle = commitsOnSettle
        self.format = format
    }

    init(
        flight keyPath: WritableKeyPath<PrismFlightSettings, Double>,
        _ range: ClosedRange<Double>,
        tick: Double,
        major: Int,
        step: Double,
        clearsImport: Bool,
        format: @escaping (Double) -> String
    ) {
        self.storage = .flight(keyPath, clearsImport: clearsImport)
        self.range = range
        self.tick = tick
        self.majorEvery = major
        self.step = step
        self.defaultValue = PrismFlightSettings.prismDefault[keyPath: keyPath]
        self.commitsOnSettle = false
        self.format = format
    }

    static func attenuation(_ keyPath: WritableKeyPath<PrismFlightSettings, Double>) -> Self {
        .init(flight: keyPath, 0...95, tick: 2, major: 5, step: 1, clearsImport: true) { String(format: "%.0f%%", $0) }
    }

    static func hueDrift(_ keyPath: WritableKeyPath<PrismFlightSettings, Double>) -> Self {
        .init(flight: keyPath, -25...25, tick: 1, major: 5, step: 0.5, clearsImport: true) { String(format: "%+.1f°", $0) }
    }

    func value(in settings: PrismSettings) -> Double {
        switch storage {
        case .float(let keyPath): return Double(settings[keyPath: keyPath])
        case .flight(let keyPath, _): return settings.flight[keyPath: keyPath]
        }
    }

    /// Writes only real changes, so sub-step drags never invalidate the preview.
    func set(_ newValue: Double, in settings: inout PrismSettings) {
        switch storage {
        case .float(let keyPath):
            let value = Float(newValue)
            if settings[keyPath: keyPath] != value {
                settings[keyPath: keyPath] = value
            }
        case .flight(let keyPath, let clearsImport):
            var flight = settings.flight
            flight[keyPath: keyPath] = newValue
            // Editing an individual primary returns from an imported matrix to the Oklab solver.
            if clearsImport {
                flight.importedInsetRowMajor = nil
            }
            if flight != settings.flight {
                settings.flight = flight
            }
        }
    }

    func isModified(_ value: Double) -> Bool {
        abs(value - defaultValue) > step * 0.5
    }

    func clamp(_ value: Double) -> Double {
        max(range.lowerBound, min(range.upperBound, value))
    }

    /// Snaps to `step`, landing bit-exactly on the default so presets still compare equal.
    func quantize(_ value: Double) -> Double {
        let snapped = clamp((value / step).rounded() * step)
        return abs(snapped - defaultValue) < step * 0.5 ? defaultValue : snapped
    }
}

// MARK: - Ruler Dial

/// Horizontal tick-mark scrubber in the style of the Photos editor: the ruler slides under a
/// fixed yellow needle. Dragging left raises the value, dragging right lowers it.
///
/// `value` follows the drag live, unless `spec.commitsOnSettle` is set: then the drag only updates
/// `pendingValue`, and `value` is written once when the finger lifts.
struct PhotosRulerDial: View {
    @Binding var value: Double
    @Binding var pendingValue: Double?
    let spec: EditorRulerSpec
    let label: String

    /// Unquantized value the current drag started from; re-based whenever the drag overshoots an end.
    @State private var dragBase: Double?
    /// Unquantized needle position while dragging, so the ruler glides between value steps.
    @State private var dragValue: Double?
    /// Resets even when the system cancels the gesture, unlike `onEnded`.
    @GestureState private var isDragging = false

    private static let pointsPerTick: CGFloat = 8

    var body: some View {
        ZStack {
            RulerTicks(
                value: dragValue ?? spec.clamp(value),
                range: spec.range,
                tick: spec.tick,
                majorEvery: spec.majorEvery,
                defaultValue: spec.defaultValue,
                pointsPerTick: Self.pointsPerTick
            )
            Capsule()
                .fill(Color.yellow)
                .frame(width: 2.5, height: 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(scrubGesture)
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                EditorHaptics.selection.selectionChanged()
                withAnimation(.snappy(duration: 0.25)) {
                    value = spec.defaultValue
                }
            }
        )
        .onChange(of: isDragging) { _, dragging in
            if !dragging { endDrag() }
        }
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(spec.format(pendingValue ?? value))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = spec.quantize(value + spec.tick)
            case .decrement: value = spec.quantize(value - spec.tick)
            @unknown default: break
            }
        }
        .accessibilityAction(named: "Reset") { value = spec.defaultValue }
    }

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($isDragging) { _, state, _ in state = true }
            .onChanged { gesture in
                if dragBase == nil {
                    EditorHaptics.selection.prepare()
                }
                let base = dragBase ?? spec.clamp(value)
                let travel = Double(gesture.translation.width / Self.pointsPerTick) * spec.tick
                let position = spec.clamp(base - travel)
                // Re-base at the ends so reversing direction responds immediately.
                dragBase = position + travel
                let previous = dragValue ?? spec.clamp(value)
                dragValue = position

                let currentValue = pendingValue ?? value
                let newValue = spec.quantize(position)
                let reachedDefault = newValue == spec.defaultValue && spec.isModified(currentValue)
                if majorIndex(position) != majorIndex(previous) || reachedDefault {
                    EditorHaptics.selection.selectionChanged()
                    EditorHaptics.selection.prepare()
                }
                if spec.commitsOnSettle {
                    if pendingValue != newValue {
                        pendingValue = newValue
                    }
                } else if newValue != value {
                    value = newValue
                }
            }
            .onEnded { _ in endDrag() }
    }

    private func endDrag() {
        dragBase = nil
        guard let position = dragValue else { return }
        if spec.commitsOnSettle {
            value = spec.quantize(position)
            pendingValue = nil
        }
        // Settle from the free-gliding position onto the committed step.
        withAnimation(.snappy(duration: 0.15)) {
            dragValue = nil
        }
    }

    private func majorIndex(_ value: Double) -> Int {
        Int((value / (spec.tick * Double(spec.majorEvery)) + 1e-6).rounded(.down))
    }
}

@MainActor
private enum EditorHaptics {
    static let selection = UISelectionFeedbackGenerator()
}

/// Draws only the ticks visible around `value`. Animatable so Reset slides the ruler into place.
@Animatable
private struct RulerTicks: View {
    var value: Double
    @AnimatableIgnored var range: ClosedRange<Double>
    @AnimatableIgnored var tick: Double
    @AnimatableIgnored var majorEvery: Int
    @AnimatableIgnored var defaultValue: Double
    @AnimatableIgnored var pointsPerTick: CGFloat

    var body: some View {
        Canvas { context, size in
            let center = size.width / 2
            let reach = Double(center / pointsPerTick) + 1
            let position = value / tick
            // Ticks sit on whole multiples of `tick`, so majors land on round values.
            let first = max((range.lowerBound / tick - 1e-6).rounded(.up), (position - reach).rounded(.up))
            let last = min((range.upperBound / tick + 1e-6).rounded(.down), (position + reach).rounded(.down))
            guard first <= last else { return }

            for index in Int(first)...Int(last) {
                let x = center + CGFloat(Double(index) - position) * pointsPerTick
                let isMajor = index.isMultiple(of: majorEvery)
                let height: CGFloat = isMajor ? 18 : 10
                let edgeFade = 1 - pow(min(1, abs(x - center) / max(1, center)), 2) * 0.85
                let rect = CGRect(x: x - 0.5, y: (size.height - height) / 2, width: 1, height: height)
                context.fill(
                    Path(rect),
                    with: .color(.white.opacity((isMajor ? 0.9 : 0.45) * edgeFade))
                )
            }

            // Small dot above the ruler marks the default value.
            let defaultX = center + CGFloat(defaultValue / tick - position) * pointsPerTick
            if defaultX > 0, defaultX < size.width {
                context.fill(
                    Path(ellipseIn: CGRect(x: defaultX - 2, y: 0, width: 4, height: 4)),
                    with: .color(.white.opacity(0.8))
                )
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Dial Button

private struct EditorDialButton: View, Equatable {
    let control: EditorControl
    let progress: Double
    let isModified: Bool
    let isSelected: Bool
    let action: () -> Void

    /// Ignores `action`: it only captures the control and stable state storage. This keeps the
    /// untouched dials from re-rendering on every tick of a drag.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.control == rhs.control
            && lhs.progress == rhs.progress
            && lhs.isModified == rhs.isModified
            && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(isSelected ? 0.2 : 0.09))
                    Circle()
                        .strokeBorder(Color.white.opacity(isSelected ? 0.45 : 0.2), lineWidth: 2)
                    if isModified {
                        // Clockwise from 12 o'clock above the default, counter-clockwise below it.
                        Circle()
                            .inset(by: 1)
                            .trim(from: progress < 0 ? 1 + progress : 0, to: progress < 0 ? 1 : progress)
                            .stroke(Color.yellow, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    Image(systemName: control.icon)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(control.iconColor)
                }
                .frame(width: 46, height: 46)
                .overlay(alignment: .topTrailing) {
                    if isModified {
                        Circle()
                            .fill(Color.yellow)
                            .stroke(Color.black, lineWidth: 1.5)
                            .frame(width: 8, height: 8)
                    }
                }

                Text(control.shortLabel)
                    .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.yellow : Color.white.opacity(0.7))
                    .lineLimit(1)
                    .fixedSize()
            }
            .frame(width: 58, height: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(control.title)
        .accessibilityValue(isModified ? "Modified" : "Default")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .foregroundStyle(chip.isActive ? Color.black : Color.white.opacity(0.9))
            .background(chip.isActive ? Color.yellow : Color.white.opacity(0.12), in: Capsule())
            .contentShape(Rectangle().inset(by: -3))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chip.isActive ? .isSelected : [])
    }
}

// MARK: - Matrix Import

/// Text entry for a 3×3 inset matrix or the Prism Primary Tool's "Copy HLSL" output.
private struct PrismMatrixImportSheet: View {
    let onApply: ([Double]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var showParseError = false

    private var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Paste 9 row-major numbers, or Copy HLSL from the Prism Primary Tool.")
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
                        Text("Could not parse a valid invertible 3×3 matrix.")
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
                        if let matrix = PrismPrimaryAuthoring.parseInsetMatrix(from: text) {
                            onApply(matrix)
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

// MARK: - Curve Presets

extension PrismSettings {
    /// Copies only the tone-curve and chroma grade, leaving exposure, HDR, primaries, RAW, and export alone.
    mutating func applyToneCurve(of preset: PrismSettings) {
        contrastFunction = preset.contrastFunction
        anchorIn = preset.anchorIn
        anchorOut = preset.anchorOut
        contrast = preset.contrast
        deepShadowSlider = preset.deepShadowSlider
        highlightDefinition = preset.highlightDefinition
        shadowSoftness = preset.shadowSoftness
        highlightIntensity = preset.highlightIntensity
        shadowBrightness = preset.shadowBrightness
        saturation = preset.saturation
        highlightSaturation = preset.highlightSaturation
        blowout = preset.blowout
    }

    func matchesToneCurve(of preset: PrismSettings) -> Bool {
        var candidate = self
        candidate.applyToneCurve(of: preset)
        return candidate == self
    }
}
