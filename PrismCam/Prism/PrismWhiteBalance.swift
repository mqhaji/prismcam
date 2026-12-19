import simd

/// Real-time white balance trim: a Bradford chromatic adaptation in scene-linear BT.709, applied on the
/// GPU before exposure and Prism. The RAW itself always stays demosaiced at its as-shot white balance.
///
/// Uses only stack-allocated SIMD math, because dragging the
/// trim rebuilds the uniforms on every step.
enum PrismWhiteBalance {
    /// CCT of D65, the white of scene-linear BT.709.
    private static let d65Kelvin = 6504.0
    private static let kelvinLimits = 2000.0...20000.0
    /// CIE 1960 UCS distance from the Planckian locus per tint unit.
    private static let duvPerTintUnit = 0.0005

    private static let d65xy = SIMD2<Double>(0.3127, 0.3290)

    private static let bradford = simd_double3x3(rows: [
        SIMD3<Double>(0.8951, 0.2664, -0.1614),
        SIMD3<Double>(-0.7502, 1.7135, 0.0367),
        SIMD3<Double>(0.0389, -0.0685, 1.0296),
    ])

    private static let bt709ToXYZ = simd_double3x3(rows: [
        SIMD3<Double>(0.4123907993, 0.3575843394, 0.1804807884),
        SIMD3<Double>(0.2126390059, 0.7151686788, 0.0721923154),
        SIMD3<Double>(0.0193308187, 0.1191947798, 0.9505321522),
    ])

    private static let bt709ToLMS = bradford * bt709ToXYZ
    private static let lmsToBT709 = bt709ToLMS.inverse
    private static let d65LMS = bradford * xyz(fromXY: d65xy)
    private static let d65uv = uv1960(fromXY: d65xy)
    private static let planckianAtD65 = planckianLocus(kelvin: d65Kelvin).uv

    /// Linear BT.709 matrix that neutralizes an assumed illuminant, offset from D65, back to D65.
    /// - Parameters:
    ///   - tempOffset: Kelvin. Positive assumes a bluer illuminant, so the image gets warmer.
    ///   - tintOffset: Tint units. Positive assumes a greener illuminant, so the image shifts to magenta.
    static func adaptationMatrix(tempOffset: Float, tintOffset: Float) -> simd_float3x3 {
        guard tempOffset != 0 || tintOffset != 0 else { return matrix_identity_float3x3 }

        let kelvin = min(max(d65Kelvin + Double(tempOffset), kelvinLimits.lowerBound), kelvinLimits.upperBound)
        let locus = planckianLocus(kelvin: kelvin)
        // D65 sits slightly above the Planckian locus (duv ≈ +0.003). Shifting the locus to pass through
        // D65 makes the trim start at exact identity, so the first step off zero never adds a tint jump.
        let sourceUV = d65uv + (locus.uv - planckianAtD65) + locus.normal * (Double(tintOffset) * duvPerTintUnit)

        let sourceLMS = bradford * xyz(fromXY: xy(fromUV1960: sourceUV))
        let matrix = lmsToBT709 * simd_double3x3(diagonal: d65LMS / sourceLMS) * bt709ToLMS
        return simd_float3x3(
            SIMD3<Float>(matrix.columns.0),
            SIMD3<Float>(matrix.columns.1),
            SIMD3<Float>(matrix.columns.2)
        )
    }

    /// Planckian locus in CIE 1960 UCS (Krystek's rational approximation) with its unit normal,
    /// which points to the green side (positive duv).
    static func planckianLocus(kelvin t: Double) -> (uv: SIMD2<Double>, normal: SIMD2<Double>) {
        let numerator = SIMD2(
            0.860117757 + 1.54118254e-4 * t + 1.28641212e-7 * t * t,
            0.317398726 + 4.22806245e-5 * t + 4.20481691e-8 * t * t
        )
        let denominator = SIMD2(
            1.0 + 8.42420235e-4 * t + 7.08145163e-7 * t * t,
            1.0 - 2.89741816e-5 * t + 1.61456053e-7 * t * t
        )
        let numeratorSlope = SIMD2(
            1.54118254e-4 + 2.0 * 1.28641212e-7 * t,
            4.22806245e-5 + 2.0 * 4.20481691e-8 * t
        )
        let denominatorSlope = SIMD2(
            8.42420235e-4 + 2.0 * 7.08145163e-7 * t,
            -2.89741816e-5 + 2.0 * 1.61456053e-7 * t
        )
        let uv = numerator / denominator
        // d(uv)/dT points toward blue (u and v both fall), so rotating it clockwise gives the green side.
        let tangent = (numeratorSlope - uv * denominatorSlope) / denominator
        return (uv, simd_normalize(SIMD2(tangent.y, -tangent.x)))
    }

    private static func uv1960(fromXY xy: SIMD2<Double>) -> SIMD2<Double> {
        SIMD2(4.0 * xy.x, 6.0 * xy.y) / (-2.0 * xy.x + 12.0 * xy.y + 3.0)
    }

    private static func xy(fromUV1960 uv: SIMD2<Double>) -> SIMD2<Double> {
        SIMD2(3.0 * uv.x, 2.0 * uv.y) / (2.0 * uv.x - 8.0 * uv.y + 4.0)
    }

    private static func xyz(fromXY xy: SIMD2<Double>) -> SIMD3<Double> {
        SIMD3(xy.x / xy.y, 1.0, (1.0 - xy.x - xy.y) / xy.y)
    }
}
