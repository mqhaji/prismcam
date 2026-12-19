import Foundation
import simd

// MARK: - Enums matching prism_standalone.hlsl v1.1.0

enum PrismContrastFunction: Int32, CaseIterable, Codable, Identifiable, Sendable {
    case anchored = 0
    case pow = 1

    var id: Int32 { rawValue }
    var displayName: String {
        switch self {
        case .anchored: return "Anchored"
        case .pow: return "Power (POW)"
        }
    }
}

enum PrismShoulderMode: Int32, CaseIterable, Codable, Identifiable, Sendable {
    case cInfinityRolloff = 0
    case cInfinityReinhard = 1

    var id: Int32 { rawValue }
    var displayName: String {
        switch self {
        case .cInfinityRolloff: return "C∞ Rolloff"
        case .cInfinityReinhard: return "C∞ Reinhard"
        }
    }
}

enum PrismGamutTarget: Int32, CaseIterable, Codable, Identifiable, Sendable {
    case off = 0
    case bt709 = 1
    case displayP3 = 2
    case bt2020 = 3

    var id: Int32 { rawValue }
    var displayName: String {
        switch self {
        case .off: return "Off"
        case .bt709: return "BT.709"
        case .displayP3: return "Display P3"
        case .bt2020: return "BT.2020"
        }
    }
}

enum PrismInputGamutMode: Int32, Codable, Sendable {
    case off = 0
    case cieLocus = 1
    case bt709 = 2
    case displayP3 = 3
    case bt2020 = 4
}

enum PrismAuthoringGamut: String, CaseIterable, Codable, Identifiable, Sendable {
    case bt709
    case p3
    case bt2020

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .bt709: return "BT.709"
        case .p3: return "Display P3"
        case .bt2020: return "BT.2020"
        }
    }
}

// MARK: - Export & Capture Options

enum SDRTransferFunction: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Encodes pure L^(1/2.2) pixels and embeds a Pure Gamma 2.2 ICC profile.
    /// Exact on both unmanaged 2.2 displays and color-managed displays.
    case gamma22ICC
    /// Encodes pure L^(1/2.2) pixels tagged as sRGB (for legacy pipelines that ignore ICC profiles).
    case gamma22RawSRGBTag
    /// Standard IEC 61966-2-1 sRGB piecewise curve.
    case sRGB

    var id: String { rawValue }

    /// Curve name for compact labels.
    var shortLabel: String {
        self == .sRGB ? "sRGB" : "γ2.2"
    }

    var displayName: String {
        switch self {
        case .gamma22ICC: return "Gamma 2.2 (ICC)"
        case .gamma22RawSRGBTag: return "Gamma 2.2 (Raw)"
        case .sRGB: return "sRGB (Piecewise)"
        }
    }

    var subtitle: String {
        switch self {
        case .gamma22ICC:
            return "Pure 2.2 power curve with matching ICC profile — accurate on both 2.2 and color-managed displays."
        case .gamma22RawSRGBTag:
            return """
                Pure 2.2 pixel values tagged as sRGB — avoids shadow crush on unmanaged 2.2 displays \
                if ICC is stripped.
                """
        case .sRGB:
            return "Standard piecewise sRGB encoding."
        }
    }
}

/// Container of an exported photo, chosen separately for HDR and SDR exports.
enum ExportFileFormat: String, CaseIterable, Codable, Identifiable, Sendable {
    case heic10
    case jpeg

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .heic10: return "HEIC 10-bit"
        case .jpeg: return "JPEG"
        }
    }

    var fileExtension: String {
        switch self {
        case .heic10: return "heic"
        case .jpeg: return "jpg"
        }
    }

    var isHEIC: Bool { self == .heic10 }
}

/// Which rendition an export carries.
enum ExportDynamicRange: String, CaseIterable, Codable, Identifiable, Sendable {
    /// SDR base photo plus an ISO 21496-1 RGB gain map.
    case hdr
    /// SDR photo alone.
    case sdr

    var id: String { rawValue }
}

enum RAWCaptureMode: String, CaseIterable, Codable, Identifiable, Sendable {
    /// True single-frame Bayer sensor RAW — zero Apple Smart HDR / Deep Fusion / sharpening.
    case bayerRAW
    /// Apple ProRAW decoded strictly linearly (boostAmount=0, localToneMapAmount=0).
    case linearProRAW

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .bayerRAW: return "Pure Bayer RAW"
        case .linearProRAW: return "Linear ProRAW"
        }
    }
}

// MARK: - Flight-First Primary Authoring Parameters

struct PrismFlightSettings: Codable, Hashable, Sendable {
    var gamut: PrismAuthoringGamut = .bt709
    var strength: Double = 1.0
    var rAtten: Double = 75.0
    var rHue: Double = 6.0
    var gAtten: Double = 85.0
    var gHue: Double = -2.0
    var bAtten: Double = 78.0
    var bHue: Double = 0.0

    /// Optional custom 3x3 row-major inset matrix imported from Prism Primary Tool.
    /// When non-nil (9 finite values), overrides Flight-First Oklab solving.
    var importedInsetRowMajor: [Double]?
    /// Insets at attenuation 0 and 1 that came with `importedInsetRowMajor`. Nil derives them from it.
    var importedInsetLowRowMajor: [Double]?
    var importedInsetHighRowMajor: [Double]?

    static let prismDefault = PrismFlightSettings()

    static let abneyNeutral = PrismFlightSettings(
        gamut: .bt709, strength: 1.0,
        rAtten: 75, rHue: 0,
        gAtten: 85, gHue: 0,
        bAtten: 78, bHue: 0
    )

    static let warmFire = PrismFlightSettings(
        gamut: .bt709, strength: 1.0,
        rAtten: 75, rHue: 14,
        gAtten: 85, gHue: -5,
        bAtten: 78, bHue: 0
    )

    static let coolCinema = PrismFlightSettings(
        gamut: .bt709, strength: 1.0,
        rAtten: 75, rHue: 3,
        gAtten: 85, gHue: 4,
        bAtten: 78, bHue: -6
    )

    static let bluePurple = PrismFlightSettings(
        gamut: .bt709, strength: 1.0,
        rAtten: 75, rHue: 6,
        gAtten: 85, gHue: -2,
        bAtten: 78, bHue: 10
    )

    static let punchyNeon = PrismFlightSettings(
        gamut: .bt709, strength: 1.0,
        rAtten: 75, rHue: 12,
        gAtten: 85, gHue: 6,
        bAtten: 78, bHue: -10
    )

    static let wideP3Filmic = PrismFlightSettings(
        gamut: .p3, strength: 1.0,
        rAtten: 75, rHue: 6,
        gAtten: 85, gHue: -2,
        bAtten: 78, bHue: 0
    )

    static let neutralNoInset = PrismFlightSettings(
        gamut: .bt709, strength: 1.0,
        rAtten: 0, rHue: 0,
        gAtten: 0, gHue: 0,
        bAtten: 0, bHue: 0
    )

    /// Presets in display order, shared by every preset picker.
    static let presets: [(title: String, flight: PrismFlightSettings)] = [
        ("Prism Default", .prismDefault),
        ("Wide P3 Filmic", .wideP3Filmic),
        ("Abney Neutral", .abneyNeutral),
        ("Warm Fire", .warmFire),
        ("Blue→Purple", .bluePurple),
        ("Punchy Neon", .punchyNeon),
        ("Cool Cinema", .coolCinema),
        ("Neutral", .neutralNoInset),
    ]

    mutating func applyImport(_ primaries: PrismImportedPrimaries) {
        importedInsetRowMajor = primaries.mid
        importedInsetLowRowMajor = primaries.low
        importedInsetHighRowMajor = primaries.high
    }

    /// Returns to the Flight-First Oklab solver.
    mutating func clearImport() {
        importedInsetRowMajor = nil
        importedInsetLowRowMajor = nil
        importedInsetHighRowMajor = nil
    }
}

// MARK: - Complete User Settings (Persisted & Per-Photo Re-Developable)

struct PrismSettings: Codable, Equatable, Sendable {
    // Primary authoring
    var flight: PrismFlightSettings = .prismDefault

    // Pre-Prism exposure trim (stops)
    var exposureEV: Float = 0.0

    // HDR headroom control — restrained default (+1.25 EV = 2.38x SDR white)
    // so midtones and diffuse white match SDR UI and only specular highlights extend gently into HDR.
    var hdrPeakStops: Float = 1.25

    // Gamut conditioning & targets.
    // Input gamut and the expansion guard have no UI: the physical spectral locus never clips real
    // camera colors but still catches negative-luminance noise.
    var inputGamutMode: PrismInputGamutMode = .cieLocus
    var sdrOutputGamut: PrismGamutTarget = .bt709
    var hdrOutputGamut: PrismGamutTarget = .displayP3
    var gamutExpansionGuard: Bool = true

    // Shoulder
    var shoulderMode: PrismShoulderMode = .cInfinityReinhard
    var compressionStrength: Float = 1.5
    var whiteClip: Float = 100.0

    // Tonal grading (defaults to Prism Primary Tool "Prism Recommended" curve)
    var contrastFunction: PrismContrastFunction = .pow
    var anchorIn: Float = 0.18
    var anchorOut: Float = 0.175
    var contrast: Float = 1.075
    /// Mapped via pow(x, 5) in `deepShadow`, matching authoring.js.
    var deepShadowSlider: Float = 0.0
    var highlightDefinition: Float = 1.0
    var shadowSoftness: Float = 0.56
    var highlightIntensity: Float = 1.0
    var shadowBrightness: Float = 0.72

    // Chroma grading
    var saturation: Float = 1.0
    var highlightSaturation: Float = 1.0
    /// Blends the low, mid, and high insets: 0.5 keeps the primaries as authored, more desaturates highlights.
    var attenuation: Float = 0.5

    // RAW demosaic preferences (all Apple tone curves & sharpening remain OFF)
    var captureMode: RAWCaptureMode = .bayerRAW
    var luminanceNoiseReduction: Float = 0.0
    var colorNoiseReduction: Float = 0.25
    var lensCorrectionEnabled: Bool = true
    var highlightRecoveryEnabled: Bool = true

    // White balance trim, applied on the GPU by `PrismWhiteBalance` (never re-demosaics)
    /// Kelvin delta.
    var whiteBalanceTempOffset: Float = 0.0
    /// Tint delta.
    var whiteBalanceTintOffset: Float = 0.0

    // Export preferences
    var sdrTransferFunction: SDRTransferFunction = .gamma22ICC
    var hdrExportFormat: ExportFileFormat = .heic10
    var sdrExportFormat: ExportFileFormat = .jpeg
    var saveRawDNGToPhotos: Bool = false
    var compressionQuality: Float = 0.94

    var deepShadow: Float {
        let clamped = max(0.0, min(1.0, deepShadowSlider))
        return powf(clamped, 5.0)
    }

    /// Linear peak value relative to SDR diffuse white (1.0).
    var hdrPeakLinear: Float {
        max(1.0, exp2f(hdrPeakStops))
    }

    /// True when the HDR peak leaves meaningful headroom above SDR white.
    var rendersHDR: Bool {
        hdrPeakStops > 0.05
    }

    /// Rendition saved by the shutter, which has no per-photo HDR / SDR choice.
    var defaultCaptureRange: ExportDynamicRange {
        rendersHDR ? .hdr : .sdr
    }

    func exportFileFormat(for range: ExportDynamicRange) -> ExportFileFormat {
        range == .hdr ? hdrExportFormat : sdrExportFormat
    }

    func includesHDRGainMap(for range: ExportDynamicRange) -> Bool {
        range == .hdr && rendersHDR
    }

    static let prismRecommended = PrismSettings()

    static let prismNeutralGrade: PrismSettings = {
        var s = PrismSettings()
        s.anchorIn = 0.18
        s.anchorOut = 0.18
        s.contrast = 1.0
        s.deepShadowSlider = 0.0
        s.highlightDefinition = 1.0
        s.shadowSoftness = 1.0
        s.highlightIntensity = 1.0
        s.shadowBrightness = 1.0
        s.saturation = 1.0
        s.highlightSaturation = 1.0
        s.attenuation = 0.5
        return s
    }()

    /// Quick HDR peak choices in stops above SDR white, shared by every HDR peak control.
    static let hdrPeakPresets: [(title: String, stops: Float)] = [
        ("SDR", 0.0), ("+1.25", 1.25), ("+2.0", 2.0), ("+2.3 (1k)", 2.3), ("+3.0", 3.0),
    ]

    private static let storageKey = "com.prismcam.settings.v1"

    static func loadSaved() -> PrismSettings {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
            let decoded = try? JSONDecoder().decode(PrismSettings.self, from: data)
        else {
            return .prismRecommended
        }
        return decoded.withStandardInputConditioning()
    }

    /// Settings saved by older builds can carry other input gamut / guard values, which no longer
    /// have a control to change them back.
    func withStandardInputConditioning() -> PrismSettings {
        var copy = self
        copy.inputGamutMode = PrismSettings.prismRecommended.inputGamutMode
        copy.gamutExpansionGuard = PrismSettings.prismRecommended.gamutExpansionGuard
        return copy
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - Decoding

extension PrismSettings {
    /// Settings saved by older builds lack newer keys, which keep their defaults. Failing instead would
    /// discard the saved settings or the whole gallery index.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<Value: Decodable>(_ key: CodingKeys, _ fallback: Value) throws -> Value {
            try container.decodeIfPresent(Value.self, forKey: key) ?? fallback
        }
        self.init()

        flight = try value(.flight, flight)
        exposureEV = try value(.exposureEV, exposureEV)
        hdrPeakStops = try value(.hdrPeakStops, hdrPeakStops)
        inputGamutMode = try value(.inputGamutMode, inputGamutMode)
        sdrOutputGamut = try value(.sdrOutputGamut, sdrOutputGamut)
        hdrOutputGamut = try value(.hdrOutputGamut, hdrOutputGamut)
        gamutExpansionGuard = try value(.gamutExpansionGuard, gamutExpansionGuard)
        shoulderMode = try value(.shoulderMode, shoulderMode)
        compressionStrength = try value(.compressionStrength, compressionStrength)
        whiteClip = try value(.whiteClip, whiteClip)
        contrastFunction = try value(.contrastFunction, contrastFunction)
        anchorIn = try value(.anchorIn, anchorIn)
        anchorOut = try value(.anchorOut, anchorOut)
        contrast = try value(.contrast, contrast)
        deepShadowSlider = try value(.deepShadowSlider, deepShadowSlider)
        highlightDefinition = try value(.highlightDefinition, highlightDefinition)
        shadowSoftness = try value(.shadowSoftness, shadowSoftness)
        highlightIntensity = try value(.highlightIntensity, highlightIntensity)
        shadowBrightness = try value(.shadowBrightness, shadowBrightness)
        saturation = try value(.saturation, saturation)
        highlightSaturation = try value(.highlightSaturation, highlightSaturation)
        attenuation = try value(.attenuation, attenuation)
        captureMode = try value(.captureMode, captureMode)
        luminanceNoiseReduction = try value(.luminanceNoiseReduction, luminanceNoiseReduction)
        colorNoiseReduction = try value(.colorNoiseReduction, colorNoiseReduction)
        lensCorrectionEnabled = try value(.lensCorrectionEnabled, lensCorrectionEnabled)
        highlightRecoveryEnabled = try value(.highlightRecoveryEnabled, highlightRecoveryEnabled)
        whiteBalanceTempOffset = try value(.whiteBalanceTempOffset, whiteBalanceTempOffset)
        whiteBalanceTintOffset = try value(.whiteBalanceTintOffset, whiteBalanceTintOffset)
        sdrTransferFunction = try value(.sdrTransferFunction, sdrTransferFunction)
        let legacyFormats = try LegacyExportFormats(from: decoder)
        hdrExportFormat = try value(.hdrExportFormat, legacyFormats.hdr ?? hdrExportFormat)
        sdrExportFormat = try value(.sdrExportFormat, legacyFormats.sdr ?? sdrExportFormat)
        saveRawDNGToPhotos = try value(.saveRawDNGToPhotos, saveRawDNGToPhotos)
        compressionQuality = try value(.compressionQuality, compressionQuality)
    }

    /// Reads the single `exportFormat` key of older builds, which combined the container with HDR or SDR.
    /// Decode-only: new files never contain it.
    private struct LegacyExportFormats: Decodable {
        private enum CodingKeys: String, CodingKey {
            case exportFormat
        }

        var hdr: ExportFileFormat?
        var sdr: ExportFileFormat?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decodeIfPresent(String.self, forKey: .exportFormat) {
            case "heic10GainMap": hdr = .heic10
            case "jpegGainMap": hdr = .jpeg
            case "heic10SDR": sdr = .heic10
            case "jpegSDR": sdr = .jpeg
            default: break
            }
        }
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
        attenuation = preset.attenuation
    }

    func matchesToneCurve(of preset: PrismSettings) -> Bool {
        var candidate = self
        candidate.applyToneCurve(of: preset)
        return candidate == self
    }
}

// MARK: - Visual Edits

extension PrismSettings {
    /// Applies the whole look of `preset` (tone, color, primaries, RAW development), keeping the
    /// capture source and every export preference.
    mutating func resetVisualEdits(to preset: PrismSettings) {
        var next = preset
        next.captureMode = captureMode
        next.sdrOutputGamut = sdrOutputGamut
        next.hdrOutputGamut = hdrOutputGamut
        next.sdrTransferFunction = sdrTransferFunction
        next.hdrExportFormat = hdrExportFormat
        next.sdrExportFormat = sdrExportFormat
        next.saveRawDNGToPhotos = saveRawDNGToPhotos
        next.compressionQuality = compressionQuality
        self = next
    }

    /// True when the look differs from Prism Recommended, whatever the capture and export choices.
    var hasVisualEdits: Bool {
        var recommended = self
        recommended.resetVisualEdits(to: .prismRecommended)
        return recommended != self
    }
}

// MARK: - GPU Uniform Buffer Layout (must match PrismUniforms in PrismShaders.metal exactly)

struct PrismUniforms {
    var insetCol0: SIMD4<Float>
    var insetCol1: SIMD4<Float>
    var insetCol2: SIMD4<Float>

    var outsetCol0: SIMD4<Float>
    var outsetCol1: SIMD4<Float>
    var outsetCol2: SIMD4<Float>

    /// xyz = y_weights, w = exposureMultiplier
    var yWeights: SIMD4<Float>
    /// x = anchor_in, y = anchor_out, z = tone_map_peak, w = tone_map_white_clip
    var anchorAndPeak: SIMD4<Float>
    /// x = contrast, y = deep_shadow, z = highlight_definition, w = shadow_softness
    var toneParams0: SIMD4<Float>
    /// x = highlight_intensity, y = shadow_brightness, z = compression_strength,
    /// w = attenuation (already resolved into inset, outset, and yWeights)
    var toneParams1: SIMD4<Float>
    /// x = saturation, y = highlight_saturation, z = splitPosition, w = displayHeadroom
    var chromaParams: SIMD4<Float>
    /// x = contrast_function, y = shoulder_mode, z = output_gamut_mode, w = input_gamut_mode
    var modes: SIMD4<Int32>
    /// x = gamut_expansion_guard (0/1), y = outputTransferMode (0 = linear, 1 = gamma22, 2 = sRGB,
    /// 3 = gamma22 pre-compensated for sRGB encoding), z = gamutWarning (0/1), w = sdrPreviewClip (0/1)
    var flags: SIMD4<Int32>

    // White balance trim (linear BT.709 -> linear BT.709), applied before exposure
    var wbCol0: SIMD4<Float>
    var wbCol1: SIMD4<Float>
    var wbCol2: SIMD4<Float>

    init(
        settings: PrismSettings,
        resolved: PrismResolvedMatrices,
        peakLinear: Float,
        outputGamut: PrismGamutTarget,
        outputTransferMode: Int32 = 0,
        splitPosition: Float = 0.0,
        displayHeadroom: Float = 1.0,
        gamutWarning: Bool = false,
        sdrPreviewClip: Bool = false
    ) {
        let formation = resolved.resolved(attenuation: settings.attenuation)
        let inset = formation.inset.columns
        let outset = formation.outset.columns
        self.insetCol0 = SIMD4<Float>(SIMD3<Float>(inset.0), 0)
        self.insetCol1 = SIMD4<Float>(SIMD3<Float>(inset.1), 0)
        self.insetCol2 = SIMD4<Float>(SIMD3<Float>(inset.2), 0)

        self.outsetCol0 = SIMD4<Float>(SIMD3<Float>(outset.0), 0)
        self.outsetCol1 = SIMD4<Float>(SIMD3<Float>(outset.1), 0)
        self.outsetCol2 = SIMD4<Float>(SIMD3<Float>(outset.2), 0)

        self.yWeights = SIMD4<Float>(SIMD3<Float>(formation.yWeights), exp2f(settings.exposureEV))
        self.anchorAndPeak = SIMD4<Float>(
            max(settings.anchorIn, 1e-6),
            max(settings.anchorOut, 0.0),
            max(peakLinear, max(settings.anchorOut, 0.0) + 1e-6),
            max(settings.whiteClip, 0.001)
        )
        self.toneParams0 = SIMD4<Float>(
            settings.contrast,
            settings.deepShadow,
            settings.highlightDefinition,
            settings.shadowSoftness
        )
        self.toneParams1 = SIMD4<Float>(
            settings.highlightIntensity,
            settings.shadowBrightness,
            max(settings.compressionStrength, 1.0),
            settings.attenuation
        )
        self.chromaParams = SIMD4<Float>(
            settings.saturation,
            settings.highlightSaturation,
            splitPosition,
            displayHeadroom
        )
        self.modes = SIMD4<Int32>(
            settings.contrastFunction.rawValue,
            settings.shoulderMode.rawValue,
            outputGamut.rawValue,
            settings.inputGamutMode.rawValue
        )
        self.flags = SIMD4<Int32>(
            settings.gamutExpansionGuard ? 1 : 0,
            outputTransferMode,
            gamutWarning ? 1 : 0,
            sdrPreviewClip ? 1 : 0
        )

        let whiteBalance = PrismWhiteBalance.adaptationMatrix(
            tempOffset: settings.whiteBalanceTempOffset,
            tintOffset: settings.whiteBalanceTintOffset
        )
        self.wbCol0 = SIMD4<Float>(whiteBalance.columns.0, 0)
        self.wbCol1 = SIMD4<Float>(whiteBalance.columns.1, 0)
        self.wbCol2 = SIMD4<Float>(whiteBalance.columns.2, 0)
    }
}
