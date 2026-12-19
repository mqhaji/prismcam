import Foundation

/// Mutually-exclusive preview display mode shared by the live viewfinder and the RAW Lab.
///
/// Replaces the former independent `splitEnabled` / `previewSDRMode` booleans, which could
/// be combined into contradictory states (e.g. split comparison while forcing SDR on both halves).
public enum PreviewDisplayMode: String, CaseIterable, Identifiable, Sendable {
    /// Clean full-screen Prism HDR (EDR) preview.
    case hdr = "HDR"
    /// Clean full-screen Gamma 2.2 SDR fallback preview.
    case sdr = "SDR"
    /// Interactive SDR (left) | HDR (right) comparison slider.
    case split = "Split"

    public var id: String { rawValue }

    public var title: String { rawValue }

    /// Resolves the mode actually rendered. When the active settings cannot produce an HDR
    /// rendition (SDR-only export format or ~0 EV of headroom), HDR and Split collapse to SDR.
    public func effective(for settings: PrismSettings) -> PreviewDisplayMode {
        Self.isSDROnly(settings) ? .sdr : self
    }

    /// True when the current Prism settings render no HDR headroom.
    public static func isSDROnly(_ settings: PrismSettings) -> Bool {
        !settings.exportFormat.includesHDRGainMap || settings.hdrPeakStops <= 0.05
    }
}
