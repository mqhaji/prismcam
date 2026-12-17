import CoreGraphics
import Foundation

/// Builds exact Pure Gamma 2.2 ICC-based `CGColorSpace` instances (for BT.709, Display P3, and BT.2020)
/// as well as standard linear/sRGB/P3 spaces for Prism's SDR and HDR export pipelines.
public enum ColorSpaceFactory {

    // D65 reference white point (CIE 1931 XYZ, Y = 1.0)
    private static let d65WhitePoint: [CGFloat] = [0.95045592705, 1.0, 1.08905775076]
    private static let zeroBlackPoint: [CGFloat] = [0.0, 0.0, 0.0]
    private static let pureGamma22: [CGFloat] = [2.2, 2.2, 2.2]

    // Column-major primary-to-XYZ matrices for CGColorSpace(calibratedRGBWhitePoint:...)
    private static let bt709ToXYZColMajor: [CGFloat] = [
        0.4123907993, 0.2126390059, 0.0193308187,
        0.3575843394, 0.7151686788, 0.1191947798,
        0.1804807884, 0.0721923154, 0.9505321522
    ]

    private static let displayP3ToXYZColMajor: [CGFloat] = [
        0.4865709486, 0.2289745641, 0.0000000000,
        0.2656676932, 0.6917385218, 0.0451133819,
        0.1982172852, 0.0792869141, 1.0439443689
    ]

    private static let bt2020ToXYZColMajor: [CGFloat] = [
        0.6369580483, 0.2627002120, 0.0000000000,
        0.1446169036, 0.6779980715, 0.0280726930,
        0.1688809752, 0.0593017165, 1.0609850577
    ]

    /// Working linear BT.709 color space (unbounded float, matches `prism::BT709` input/output).
    public static let extendedLinearBT709: CGColorSpace = {
        CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    }()

    /// Pure Gamma 2.2 ICC color space with BT.709 / sRGB primaries and D65 white point.
    public static let bt709Gamma22ICC: CGColorSpace = {
        makePureGamma22ICC(matrixColMajor: bt709ToXYZColMajor) ?? CGColorSpace(name: CGColorSpace.sRGB)!
    }()

    /// Pure Gamma 2.2 ICC color space with Display P3 primaries and D65 white point.
    public static let displayP3Gamma22ICC: CGColorSpace = {
        makePureGamma22ICC(matrixColMajor: displayP3ToXYZColMajor) ?? CGColorSpace(name: CGColorSpace.displayP3)!
    }()

    /// Pure Gamma 2.2 ICC color space with BT.2020 primaries and D65 white point.
    public static let bt2020Gamma22ICC: CGColorSpace = {
        makePureGamma22ICC(matrixColMajor: bt2020ToXYZColMajor) ?? CGColorSpace(name: CGColorSpace.itur_2020_sRGBGamma)!
    }()

    public static let sRGB: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    public static let displayP3: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    public static let bt2020SRGB: CGColorSpace = CGColorSpace(name: CGColorSpace.itur_2020_sRGBGamma)!

    /// Returns the appropriate SDR output `CGColorSpace` for the user's selected gamut & transfer function.
    public static func sdrColorSpace(
        gamut: PrismGamutTarget,
        transfer: SDRTransferFunction
    ) -> CGColorSpace {
        switch transfer {
        case .gamma22ICC:
            switch gamut {
            case .off, .bt709: return bt709Gamma22ICC
            case .displayP3: return displayP3Gamma22ICC
            case .bt2020: return bt2020Gamma22ICC
            }
        case .gamma22RawSRGBTag, .sRGB:
            switch gamut {
            case .off, .bt709: return sRGB
            case .displayP3: return displayP3
            case .bt2020: return bt2020SRGB
            }
        }
    }

    private static func makePureGamma22ICC(matrixColMajor: [CGFloat]) -> CGColorSpace? {
        guard let calibrated = CGColorSpace(
            calibratedRGBWhitePoint: d65WhitePoint,
            blackPoint: zeroBlackPoint,
            gamma: pureGamma22,
            matrix: matrixColMajor
        ),
        let iccData = calibrated.copyICCData(),
        let iccSpace = CGColorSpace(iccData: iccData) else {
            return nil
        }
        return iccSpace
    }
}
