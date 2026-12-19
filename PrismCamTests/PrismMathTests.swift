import CoreImage
import ImageIO
import Metal
import MetalKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
import simd

@testable import PrismCam

/// Row-major views of the resolved matrices, as printed by prism_standalone.hlsl and authoring.js.
extension PrismResolvedMatrices {
    fileprivate var insetLowRowMajor: [Double] { rowMajor(insetLow) }
    fileprivate var insetMidRowMajor: [Double] { rowMajor(midpoint.inset) }
    fileprivate var insetHighRowMajor: [Double] { rowMajor(insetHigh) }
    fileprivate var outsetMidRowMajor: [Double] { rowMajor(midpoint.outset) }
    fileprivate var yWeightsMid: [Double] { (0..<3).map { midpoint.yWeights[$0] } }
}

private func rowMajor(_ matrix: simd_double3x3) -> [Double] {
    (0..<3).flatMap { row in (0..<3).map { matrix[$0][row] } }
}

final class PrismMathTests: XCTestCase {

    // MARK: - Formation matrices

    /// `PRISM_DEFAULT_INSET_LOW`, `_MID`, and `_HIGH` from prism_standalone.hlsl v1.1.0.
    private let upstreamLow: [Double] = [
        0.973350552, 0.022717800, 0.003931648,
        0.012119424, 0.975147125, 0.012733451,
        0.006223085, 0.015837236, 0.977939679,
    ]
    private let upstreamMid: [Double] = [
        0.722870501, 0.215897356, 0.061232142,
        0.085309256, 0.816556990, 0.098133754,
        0.063217175, 0.172480004, 0.764302821,
    ]
    private let upstreamHigh: [Double] = [
        0.415864958, 0.408929830, 0.175205211,
        0.248168346, 0.534817959, 0.217013696,
        0.187437208, 0.305461026, 0.507101766,
    ]

    private func assertEqual(
        _ actual: [Double], _ expected: [Double], accuracy: Double, _ name: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(actual.count, expected.count, name, file: file, line: line)
        for (index, pair) in zip(actual, expected).enumerated() {
            XCTAssertEqual(pair.0, pair.1, accuracy: accuracy, "\(name)[\(index)]", file: file, line: line)
        }
    }

    private func assertTriplet(
        _ resolved: PrismResolvedMatrices, low: [Double], mid: [Double], high: [Double], accuracy: Double,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        assertEqual(resolved.insetLowRowMajor, low, accuracy: accuracy, "low", file: file, line: line)
        assertEqual(resolved.insetMidRowMajor, mid, accuracy: accuracy, "mid", file: file, line: line)
        assertEqual(resolved.insetHighRowMajor, high, accuracy: accuracy, "high", file: file, line: line)
    }

    func testPrismDefaultMatricesMatchStandaloneHLSL() {
        let resolved = PrismPrimaryAuthoring.resolve(.prismDefault)
        assertTriplet(resolved, low: upstreamLow, mid: upstreamMid, high: upstreamHigh, accuracy: 1e-9)

        let expectedOutset: [Double] = [
            1.432315985, -0.364346774, -0.067969211,
            -0.139177176, 1.294197307, -0.155020130,
            -0.087061946, -0.261925217, 1.348987163,
        ]
        assertEqual(resolved.outsetMidRowMajor, expectedOutset, accuracy: 1e-6, "outset")
        assertEqual(resolved.yWeightsMid, [0.198745886, 0.829186054, -0.027931941], accuracy: 1e-6, "yWeights")

        let product = PrismPrimaryAuthoring.m3mul(resolved.insetMidRowMajor, resolved.outsetMidRowMajor)
        assertEqual(product, PrismPrimaryAuthoring.identity3, accuracy: 1e-9, "inset * outset")

        XCTAssertEqual(resolved.midpoint.boundaryToeMarginPercent, 8.01, accuracy: 0.05)
    }

    /// `ResolveAttenuationInset`: quadratic from low to mid, linear from mid to high.
    func testAttenuationBlendsTheInsetTriplet() {
        let resolved = PrismPrimaryAuthoring.resolve(.prismDefault)
        func blend(_ from: [Double], _ to: [Double], _ weight: Double) -> [Double] {
            zip(from, to).map { $0 * (1 - weight) + $1 * weight }
        }
        let (low, mid, high) = (resolved.insetLowRowMajor, resolved.insetMidRowMajor, resolved.insetHighRowMajor)
        let expected: [(attenuation: Float, inset: [Double], accuracy: Double)] = [
            (-1, low, 0),
            (0, low, 0),
            (0.25, blend(low, mid, 0.25), 1e-15),
            (0.5, mid, 0),
            (0.75, blend(mid, high, 0.5), 1e-15),
            (1, high, 0),
            (2, high, 0),
        ]
        for (attenuation, inset, accuracy) in expected {
            let formation = resolved.resolved(attenuation: attenuation)
            assertEqual(rowMajor(formation.inset), inset, accuracy: accuracy, "inset at \(attenuation)")
        }

        XCTAssertEqual(resolved.resolved(attenuation: 0.5), resolved.midpoint)
    }

    func testEveryAttenuationInvertsAndPreservesWhite() {
        let white = SIMD3<Double>(repeating: 1)
        for preset in PrismFlightSettings.presets {
            let resolved = PrismPrimaryAuthoring.resolve(preset.flight)
            for attenuation in stride(from: Float(0), through: 1, by: 0.05) {
                let name = "\(preset.title) at \(attenuation)"
                let formation = resolved.resolved(attenuation: attenuation)
                assertEqual(
                    rowMajor(formation.inset * formation.outset), PrismPrimaryAuthoring.identity3,
                    accuracy: 1e-9, name)
                let formedWhite = formation.inset * white
                assertEqual((0..<3).map { formedWhite[$0] }, [1, 1, 1], accuracy: 1e-6, name)
                // Y of the formed white is the Y of BT.709 white.
                XCTAssertEqual(simd_dot(formation.yWeights, formedWhite), 1, accuracy: 1e-6, name)
            }
        }
    }

    func testBoundaryToeMarginFollowsAttenuation() {
        let resolved = PrismPrimaryAuthoring.resolve(.prismDefault)
        let margins = [0, 0.25, 0.5, 0.75, 1].map { resolved.boundaryToeMarginPercent(attenuation: $0) }
        XCTAssertEqual(margins, margins.sorted())
        // Reference: authoring.js v1.1.0.
        assertEqual(margins, [0.40203, 1.97471, 8.01150, 18.59655, 34.55031], accuracy: 1e-5, "margin")
    }

    // MARK: - Flight-First solver

    func testFlightFirstOklabSolverConvergesToPrismDefaultTriplet() {
        // The smallest possible edit leaves the closed-form fast path.
        var flight = PrismFlightSettings.prismDefault
        flight.rAtten = 75.0.nextUp
        XCTAssertNotEqual(flight, .prismDefault)
        assertTriplet(
            PrismPrimaryAuthoring.resolve(flight),
            low: upstreamLow, mid: upstreamMid, high: upstreamHigh, accuracy: 1e-7)
    }

    /// Reference triplets come from running authoring.js v1.1.0.
    func testSolvedTripletsMatchAuthoringJS() {
        assertTriplet(
            PrismPrimaryAuthoring.resolve(.wideP3Filmic),
            low: [
                0.801020866, 0.193692470, 0.005286664,
                0.043355987, 0.944566955, 0.012077058,
                0.022538294, 0.085982897, 0.891478809,
            ],
            mid: [
                0.605386424, 0.332192438, 0.062421138,
                0.104451659, 0.802559207, 0.092989134,
                0.072341776, 0.223623184, 0.704035040,
            ],
            high: [
                0.351232436, 0.475313260, 0.173454304,
                0.244516168, 0.553993909, 0.201489923,
                0.177012433, 0.353133057, 0.469854510,
            ],
            accuracy: 1e-7)
        // Only the midpoint of Neutral is the identity: upstream attenuates at least 5% at low.
        assertTriplet(
            PrismPrimaryAuthoring.resolve(.neutralNoInset),
            low: [
                0.998360655, 0.001639345, 0.000000000,
                0.001033636, 0.997864175, 0.001102189,
                0.000586747, 0.001339288, 0.998073965,
            ],
            mid: PrismPrimaryAuthoring.identity3,
            high: [
                0.939503116, 0.044809085, 0.015687798,
                0.030034909, 0.937553436, 0.032411655,
                0.023292077, 0.039015467, 0.937692456,
            ],
            accuracy: 1e-7)
    }

    // MARK: - Matrix import

    private let importedMatrix = [0.8, 0.15, 0.05, 0.07, 0.85, 0.08, 0.04, 0.11, 0.85]

    private func macro(_ name: String, _ m: [Double]) -> String {
        let rows = stride(from: 0, to: 9, by: 3).map { row in
            m[row..<row + 3].map { String(format: " %.9ff", $0) }.joined(separator: ", ")
        }
        return "#define \(name) float3x3( \\\n" + rows.joined(separator: ", \\\n") + ")\n"
    }

    private var exportedTriplet: String {
        macro("PRISM_DEFAULT_INSET_LOW", upstreamLow)
            + macro("PRISM_DEFAULT_INSET_MID", upstreamMid)
            + macro("PRISM_DEFAULT_INSET_HIGH", upstreamHigh)
    }

    func testImportReadsTheFullTriplet() throws {
        // "Copy HLSL": the PRISM_INSET that follows is already blended, so it must not win over the macros.
        let copied = """
            // Generated by Prism Primary Tool v1.1.0 (gamut=bt709, R=75%/6 deg)
            \(exportedTriplet)
            static const float3x3 PRISM_INSET = {
              0.9f, 0.1f, 0.0f,
              0.0f, 0.9f, 0.1f,
              0.1f, 0.0f, 0.9f
            };
            """
        // prism_standalone.hlsl / prism.slang: other matrices come first, and plain uses follow.
        let standalone = """
            #define BT709_TO_P3 float3x3( \\
              0.822462f, 0.177538f, 0.f, \\
              0.033194f, 0.966806f, 0.f, \\
              0.017083f, 0.072397f, 0.910520f)
            // PRISM_MATRICES_BEGIN
            \(exportedTriplet)// PRISM_MATRICES_END
            public static const float3x3 DEFAULT_INSET_LOW = PRISM_DEFAULT_INSET_LOW;
            Config CreateResolved(float3x3 inset_low = PRISM_DEFAULT_INSET_LOW, float compression = 1.5f) {}
            """
        for text in [copied, standalone, standalone.replacingOccurrences(of: "\n", with: "\r\n")] {
            let primaries = try XCTUnwrap(PrismPrimaryAuthoring.parseImportedPrimaries(from: text))
            XCTAssertEqual(primaries, PrismImportedPrimaries(mid: upstreamMid, low: upstreamLow, high: upstreamHigh))
        }
    }

    func testImportReadsASingleMatrix() {
        let raw = importedMatrix.map { String($0) }.joined(separator: ", ")
        let sources = [
            macro("PRISM_DEFAULT_INSET", importedMatrix),
            "static const float3x3 PRISM_INSET = {\n\(raw)\n};\nstatic const float3x3 PRISM_OUTSET = { 1, 2, 3 };",
            raw,
            "[\(raw)] // row-major",
        ]
        for text in sources {
            XCTAssertEqual(
                PrismPrimaryAuthoring.parseImportedPrimaries(from: text),
                PrismImportedPrimaries(mid: importedMatrix), text)
        }
    }

    func testImportRejectsUnusableText() {
        let rejected = [
            "",
            "0.8 0.15 0.05 0.07 0.85 0.08 0.04 0.11",
            "1 2 3 4 5 6 7 8 9 10",
            "1 0 0 1 0 0 0 0 1",
            // Copied without the last macro.
            macro("PRISM_DEFAULT_INSET_LOW", upstreamLow) + macro("PRISM_DEFAULT_INSET_MID", upstreamMid),
        ]
        for text in rejected {
            XCTAssertNil(PrismPrimaryAuthoring.parseImportedPrimaries(from: text), text)
        }
    }

    func testImportedPrimariesResolve() {
        var flight = PrismFlightSettings.warmFire
        flight.applyImport(PrismImportedPrimaries(mid: upstreamMid, low: upstreamLow, high: upstreamHigh))
        let triplet = PrismPrimaryAuthoring.resolve(flight)
        assertTriplet(triplet, low: upstreamLow, mid: upstreamMid, high: upstreamHigh, accuracy: 0)

        // Master Strength scales every matrix of the triplet.
        flight.strength = 0.5
        let half = PrismPrimaryAuthoring.resolve(flight)
        func squared(_ m: [Double]) -> [Double] { PrismPrimaryAuthoring.m3mul(m, m) }
        assertEqual(squared(half.insetLowRowMajor), upstreamLow, accuracy: 1e-9, "low")
        assertEqual(squared(half.insetMidRowMajor), upstreamMid, accuracy: 1e-9, "mid")
        assertEqual(squared(half.insetHighRowMajor), upstreamHigh, accuracy: 1e-9, "high")

        // A single matrix derives low and high as powers of mid. Reference: authoring.js v1.1.0.
        flight.strength = 1.25
        flight.applyImport(PrismImportedPrimaries(mid: importedMatrix))
        assertTriplet(
            PrismPrimaryAuthoring.resolve(flight),
            low: [
                0.880045396, 0.091196440, 0.028758164,
                0.042456134, 0.909642712, 0.047901154,
                0.023313144, 0.065672453, 0.911014402,
            ],
            mid: [
                0.758827046, 0.179509054, 0.061663901,
                0.083884739, 0.819556200, 0.096559061,
                0.048989579, 0.132982173, 0.818028248,
            ],
            high: [
                0.676861088, 0.236541047, 0.086597865,
                0.110868662, 0.759494584, 0.129636754,
                0.067829773, 0.179155862, 0.753014366,
            ],
            accuracy: 1e-8)
    }

    func testEditingAPrimaryRemovesTheWholeImport() throws {
        var settings = PrismSettings()
        settings.flight.applyImport(PrismImportedPrimaries(mid: upstreamMid, low: upstreamLow, high: upstreamHigh))

        let strength = try XCTUnwrap(EditorControl.flightStrength.ruler)
        strength.set(0.8, in: &settings)
        XCTAssertEqual(settings.flight.importedInsetLowRowMajor, upstreamLow)
        strength.set(1, in: &settings)

        let redHue = try XCTUnwrap(EditorControl.redHue.ruler)
        redHue.set(redHue.defaultValue, in: &settings)
        XCTAssertEqual(settings.flight, .prismDefault)
    }

    // MARK: - Color spaces

    func testPureGamma22ICCColorSpacesExistAndSupportOutput() {
        XCTAssertTrue(ColorSpaceFactory.bt709Gamma22ICC.supportsOutput)
        XCTAssertTrue(ColorSpaceFactory.displayP3Gamma22ICC.supportsOutput)
        XCTAssertTrue(ColorSpaceFactory.bt2020Gamma22ICC.supportsOutput)
        XCTAssertNotNil(ColorSpaceFactory.bt709Gamma22ICC.copyICCData())
        XCTAssertNotNil(ColorSpaceFactory.displayP3Gamma22ICC.copyICCData())
    }

    // MARK: - White balance trim

    private func adaptedGray(temp: Float, tint: Float) -> SIMD3<Float> {
        PrismWhiteBalance.adaptationMatrix(tempOffset: temp, tintOffset: tint) * SIMD3<Float>(repeating: 0.18)
    }

    func testWhiteBalanceIsExactIdentityAtZero() {
        XCTAssertEqual(PrismWhiteBalance.adaptationMatrix(tempOffset: 0, tintOffset: 0), matrix_identity_float3x3)
    }

    func testWhiteBalanceTrimDirections() {
        let warm = adaptedGray(temp: 1500, tint: 0)
        XCTAssertGreaterThan(warm.x, warm.y)
        XCTAssertGreaterThan(warm.y, warm.z)

        let cool = adaptedGray(temp: -1500, tint: 0)
        XCTAssertGreaterThan(cool.z, cool.y)
        XCTAssertGreaterThan(cool.y, cool.x)

        let magenta = adaptedGray(temp: 0, tint: 30)
        XCTAssertGreaterThan(magenta.x, magenta.y)
        XCTAssertGreaterThan(magenta.z, magenta.y)

        let green = adaptedGray(temp: 0, tint: -30)
        XCTAssertLessThan(green.x, green.y)
        XCTAssertLessThan(green.z, green.y)
    }

    /// D65 is not on the Planckian locus: the smallest trim must not jump away from identity.
    func testWhiteBalanceIsContinuousAroundZero() {
        for (temp, tint) in [(1, 0), (-1, 0), (0, 0.1), (0, -0.1)] as [(Float, Float)] {
            let gray = adaptedGray(temp: temp, tint: tint)
            for channel in 0..<3 {
                XCTAssertEqual(gray[channel], 0.18, accuracy: 2e-4, "temp \(temp) tint \(tint)")
            }
        }
    }

    func testPlanckianLocusMatchesReferenceChromaticity() {
        // CIE 1960 UCS of a 6504 K and a 2856 K (illuminant A) Planckian radiator.
        let daylight = PrismWhiteBalance.planckianLocus(kelvin: 6504).uv
        XCTAssertEqual(daylight.x, 0.2003, accuracy: 5e-4)
        XCTAssertEqual(daylight.y, 0.3104, accuracy: 5e-4)
        let tungsten = PrismWhiteBalance.planckianLocus(kelvin: 2856).uv
        XCTAssertEqual(tungsten.x, 0.2560, accuracy: 5e-4)
        XCTAssertEqual(tungsten.y, 0.3495, accuracy: 5e-4)
    }

    // MARK: - Shader source

    /// The runtime compiler silently drops warnings, so promote them to errors to keep the shader clean.
    func testShaderSourceCompilesWithoutWarnings() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrismShaders", withExtension: "metal"))
        let strictHeader = """
            using namespace metal;
            #pragma clang diagnostic error "-Wall"
            #pragma clang diagnostic error "-Wextra"
            """
        let source = try String(contentsOf: url, encoding: .utf8)
            .replacingOccurrences(of: "using namespace metal;", with: strictHeader)
        XCTAssertTrue(source.contains(strictHeader))

        let options = MTLCompileOptions()
        options.mathMode = .safe
        options.mathFloatingPointFunctions = .precise
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        XCTAssertNoThrow(try device.makeLibrary(source: source, options: options))
    }

    // MARK: - Tone mapping on the GPU

    private let sceneColors: [SIMD4<Float>] = [
        SIMD4(0.18, 0.18, 0.18, 1), SIMD4(8, 0.4, 0.2, 1), SIMD4(0.3, 0.5, 6, 1), SIMD4(0.5, 3, 0.25, 1),
    ]

    private func blit(_ encode: (MTLBlitCommandEncoder) -> Void) throws {
        let commands = try XCTUnwrap(PrismMetalEngine.shared.commandQueue.makeCommandBuffer())
        let encoder = try XCTUnwrap(commands.makeBlitCommandEncoder())
        encode(encoder)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertNil(commands.error)
    }

    /// Uploads row-major pixels into a private `.rgba32Float` texture.
    private func makeTexture(_ pixels: [SIMD4<Float>], width: Int) throws -> MTLTexture {
        let engine = PrismMetalEngine.shared
        let height = pixels.count / width
        let rowLength = width * MemoryLayout<SIMD4<Float>>.stride
        let buffer = try XCTUnwrap(
            engine.device.makeBuffer(bytes: pixels, length: rowLength * height, options: .storageModeShared))
        let texture = try engine.makeFloatTexture(width: width, height: height)
        try blit {
            $0.copy(
                from: buffer, sourceOffset: 0, sourceBytesPerRow: rowLength, sourceBytesPerImage: rowLength * height,
                sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        }
        return texture
    }

    /// Reads back a `.rgba32Float` texture as row-major pixels.
    private func pixels(of texture: MTLTexture) throws -> [SIMD4<Float>] {
        let count = texture.width * texture.height
        let rowLength = texture.width * MemoryLayout<SIMD4<Float>>.stride
        let buffer = try XCTUnwrap(
            texture.device.makeBuffer(length: rowLength * texture.height, options: .storageModeShared))
        try blit {
            $0.copy(
                from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                to: buffer, destinationOffset: 0, destinationBytesPerRow: rowLength,
                destinationBytesPerImage: rowLength * texture.height)
        }
        let start = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        return Array(UnsafeBufferPointer(start: start, count: count))
    }

    /// Runs `sceneColors` through the export compute kernel.
    private func tonemap(_ settings: PrismSettings, peak: Float, gamut: PrismGamutTarget) throws -> [SIMD3<Float>] {
        let output = try PrismMetalEngine.shared.runPrismCompute(
            inputTexture: makeTexture(sceneColors, width: sceneColors.count),
            uniforms: PrismUniforms(
                settings: settings, resolved: PrismPrimaryAuthoring.resolve(settings.flight),
                peakLinear: peak, outputGamut: gamut),
            outputPixelFormat: .rgba32Float)
        return try pixels(of: output).map { SIMD3($0.x, $0.y, $0.z) }
    }

    /// Reference values come from running prism_standalone.hlsl v1.1.0 with the recommended curve.
    func testToneMappingMatchesStandaloneHLSL() throws {
        let hdrPeak = PrismSettings.prismRecommended.hdrPeakLinear
        let references: [(attenuation: Float, peak: Float, gamut: PrismGamutTarget, colors: [SIMD3<Float>])] = [
            (
                0, 1, .bt709,
                [
                    SIMD3(0.175000, 0.175000, 0.175000), SIMD3(0.951643, 0.410440, 0.237361),
                    SIMD3(0.301317, 0.451920, 0.927108), SIMD3(0.441662, 0.848975, 0.271651),
                ]
            ),
            (
                0.5, 1, .bt709,
                [
                    SIMD3(0.175000, 0.175000, 0.175000), SIMD3(1.000000, 0.593079, 0.467335),
                    SIMD3(0.447180, 0.590089, 1.000000), SIMD3(0.553947, 0.883328, 0.449100),
                ]
            ),
            (
                1, 1, .bt709,
                [
                    SIMD3(0.175000, 0.175000, 0.175000), SIMD3(1.000000, 0.716640, 0.621963),
                    SIMD3(0.544817, 0.682669, 1.000000), SIMD3(0.580286, 0.928170, 0.499039),
                ]
            ),
            (
                0.25, hdrPeak, .displayP3,
                [
                    SIMD3(0.175000, 0.175000, 0.175000), SIMD3(2.097106, 0.536899, 0.314176),
                    SIMD3(0.361646, 0.579534, 1.949740), SIMD3(0.545889, 1.553869, 0.323205),
                ]
            ),
            (
                0.75, hdrPeak, .displayP3,
                [
                    SIMD3(0.175000, 0.175000, 0.175000), SIMD3(2.450409, 0.919186, 0.669172),
                    SIMD3(0.580138, 0.829112, 2.208138), SIMD3(0.684999, 1.656319, 0.488807),
                ]
            ),
        ]
        for (attenuation, peak, gamut, colors) in references {
            var settings = PrismSettings.prismRecommended
            settings.attenuation = attenuation
            let mapped = try tonemap(settings, peak: peak, gamut: gamut)
            for (index, pair) in zip(mapped, colors).enumerated() {
                for channel in 0..<3 {
                    XCTAssertEqual(
                        pair.0[channel], pair.1[channel], accuracy: 2e-5,
                        "attenuation \(attenuation) peak \(peak) color \(index) channel \(channel)")
                }
            }
        }
    }

    func testAttenuationDesaturatesHighlightsSmoothly() throws {
        var settings = PrismSettings.prismRecommended
        var previous: [Float]?
        for attenuation in stride(from: Float(0), through: 1, by: 0.05) {
            settings.attenuation = attenuation
            // Relative spread of the channels: 0 for gray, 1 for a fully saturated color.
            let saturation = try tonemap(settings, peak: 1, gamut: .bt709).map { 1 - $0.min() / $0.max() }
            XCTAssertEqual(saturation[0], 0, accuracy: 1e-5, "Gray stays gray at \(attenuation)")
            if let previous {
                for index in 1..<saturation.count {
                    let change = previous[index] - saturation[index]
                    XCTAssertLessThan(abs(change), 0.06, "Color \(index) at \(attenuation)")
                    // Blue levels off at the very top of the range, upstream as well.
                    if attenuation < 0.91 {
                        XCTAssertGreaterThan(change, 0, "Color \(index) at \(attenuation)")
                    }
                }
            }
            previous = saturation
        }
    }

    // MARK: - HDR statistics

    /// Deterministic colors spread over -0.5...6, so every size has pixels on both sides of SDR white.
    private func syntheticPixels(count: Int) -> [SIMD4<Float>] {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24) * 6.5 - 0.5
        }
        return (0..<count).map { _ in SIMD4(next(), next(), next(), 1) }
    }

    /// Scalar version of `computeHDRStatsKernel`, visiting the same every-4th-pixel grid.
    private func referenceMetrics(_ pixels: [SIMD4<Float>], width: Int) -> HDRFrameMetrics {
        var (above, total, maxPeak) = (0, 0, UInt32(10000))
        for y in stride(from: 0, to: pixels.count / width, by: 4) {
            for x in stride(from: 0, to: width, by: 4) {
                let color = pixels[y * width + x]
                let peak = max(color.x, color.y, color.z)
                total += 1
                above += peak > 1.02 ? 1 : 0
                maxPeak = max(maxPeak, UInt32(min(max(peak, 0), 64) * 10000))
            }
        }
        let peak = Float(maxPeak) / 10000
        return HDRFrameMetrics(
            peakLinear: peak, peakStopsAboveSDR: log2f(peak),
            percentPixelsInHDR: Float(above) / Float(total) * 100)
    }

    /// The kernel reduces per SIMD group, so cover grids that leave groups and threadgroups partly filled.
    func testHDRMetricsAreExactAtAnySize() throws {
        let sizes = [(1, 1), (4, 4), (5, 3), (33, 7), (127, 1), (1, 131), (129, 65), (257, 131), (1021, 767)]
        for (width, height) in sizes {
            let source = syntheticPixels(count: width * height)
            let metrics = try PrismMetalEngine.shared.measureHDRMetrics(texture: makeTexture(source, width: width))
            XCTAssertEqual(metrics, referenceMetrics(source, width: width), "\(width)x\(height)")
        }
    }

    func testHDRMetricsOfKnownHighlights() throws {
        // 131x67 samples a 33x17 grid, whose last sample is the bottom right pixel (128, 64).
        let (width, height) = (131, 67)
        let engine = PrismMetalEngine.shared
        var source = [SIMD4<Float>](repeating: SIMD4(0.5, 0.5, 0.5, 1), count: width * height)
        XCTAssertEqual(try engine.measureHDRMetrics(texture: makeTexture(source, width: width)), .sdrOnly)

        source[64 * width + 128] = SIMD4(0.1, 4, 0.1, 1)
        source[0] = SIMD4(1.5, 0.1, 0.1, 1)
        // At the threshold, so not counted.
        source[4] = SIMD4(1.02, 1.02, 1.02, 1)
        let metrics = try engine.measureHDRMetrics(texture: makeTexture(source, width: width))
        XCTAssertEqual(metrics.peakLinear, 4)
        XCTAssertEqual(metrics.peakStopsAboveSDR, 2)
        XCTAssertEqual(metrics.percentPixelsInHDR, Float(2) / Float(33 * 17) * 100)
    }

    /// The batched export path must match running each pass on its own, bit for bit.
    func testDualPassMatchesSeparatePasses() throws {
        let engine = PrismMetalEngine.shared
        let width = 129
        let input = try makeTexture(syntheticPixels(count: width * 67), width: width)
        let settings = PrismSettings.prismRecommended
        let resolved = PrismPrimaryAuthoring.resolve(settings.flight)
        let sdr = PrismUniforms(settings: settings, resolved: resolved, peakLinear: 1, outputGamut: .bt709)
        let hdr = PrismUniforms(
            settings: settings, resolved: resolved, peakLinear: settings.hdrPeakLinear, outputGamut: .displayP3)

        let dual = try engine.runDualPrismCompute(
            inputTexture: input, sdrUniforms: sdr, hdrUniforms: hdr, outputPixelFormat: .rgba32Float)
        let hdrTexture = try XCTUnwrap(dual.hdrTexture)
        func single(_ uniforms: PrismUniforms) throws -> MTLTexture {
            try engine.runPrismCompute(inputTexture: input, uniforms: uniforms, outputPixelFormat: .rgba32Float)
        }
        XCTAssertEqual(try pixels(of: dual.sdrTexture), try pixels(of: single(sdr)))
        XCTAssertEqual(try pixels(of: hdrTexture), try pixels(of: single(hdr)))
        XCTAssertEqual(dual.hdrMetrics, try engine.measureHDRMetrics(texture: hdrTexture))
        XCTAssertGreaterThan(dual.hdrMetrics.percentPixelsInHDR, 0)

        let sdrOnly = try engine.runDualPrismCompute(inputTexture: input, sdrUniforms: sdr, hdrUniforms: nil)
        XCTAssertNil(sdrOnly.hdrTexture)
        XCTAssertEqual(sdrOnly.hdrMetrics, .sdrOnly)
    }

    // MARK: - Uniform ABI & settings

    func testUniformLayoutMatchesMetal() {
        XCTAssertEqual(MemoryLayout<PrismUniforms>.stride, 256)
        XCTAssertEqual(MemoryLayout<PrismUniforms>.offset(of: \.flags), 192)
        XCTAssertEqual(MemoryLayout<PrismUniforms>.offset(of: \.wbCol0), 208)
        XCTAssertEqual(MemoryLayout<PrismUniforms>.offset(of: \.wbCol2), 240)
    }

    func testUniformsCarryTheResolvedAttenuation() {
        let resolved = PrismPrimaryAuthoring.resolve(.prismDefault)
        for attenuation: Float in [0, 0.3, 0.5, 1] {
            var settings = PrismSettings()
            settings.attenuation = attenuation
            let uniforms = PrismUniforms(settings: settings, resolved: resolved, peakLinear: 1, outputGamut: .bt709)
            let formation = resolved.resolved(attenuation: attenuation)
            XCTAssertEqual(uniforms.toneParams1.w, attenuation)
            for row in 0..<3 {
                XCTAssertEqual(uniforms.insetCol1[row], Float(formation.inset.columns.1[row]))
                XCTAssertEqual(uniforms.outsetCol2[row], Float(formation.outset.columns.2[row]))
                XCTAssertEqual(uniforms.yWeights[row], Float(formation.yWeights[row]))
            }
        }
    }

    /// JSON as written before `blowout` was replaced by `attenuation`.
    private func legacyJSON(of settings: PrismSettings) throws -> [String: Any] {
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
        var json = try XCTUnwrap(encoded as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "attenuation"))
        json["blowout"] = 0.0
        return json
    }

    func testSettingsWithBlowoutStillDecode() throws {
        var saved = PrismSettings()
        saved.contrast = 1.2
        saved.flight = .coolCinema
        saved.attenuation = 0.9
        let data = try JSONSerialization.data(withJSONObject: legacyJSON(of: saved))
        let decoded = try JSONDecoder().decode(PrismSettings.self, from: data)

        saved.attenuation = 0.5
        XCTAssertEqual(decoded, saved)
        XCTAssertEqual(try JSONDecoder().decode(PrismSettings.self, from: Data("{}".utf8)), PrismSettings())
    }

    /// A single undecodable record would empty the whole gallery.
    func testGalleryIndexWithBlowoutStillLoads() throws {
        let original = record(secondsAgo: 0)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode([original]))
        var index = try XCTUnwrap(encoded as? [[String: Any]])
        index[0]["settings"] = try legacyJSON(of: original.settings)
        let loaded = GalleryStore.decodeIndex(try JSONSerialization.data(withJSONObject: index))
        XCTAssertEqual(loaded, [original])
    }

    /// `PrismSettings.init(from:)` lists every key by hand: a forgotten one would silently reset on load.
    func testEverySettingSurvivesARoundTrip() throws {
        func keys(_ settings: PrismSettings) throws -> [String: NSObject] {
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
            return try XCTUnwrap(json as? [String: NSObject])
        }
        var changed = PrismSettings()
        changed.flight = .punchyNeon
        changed.flight.applyImport(PrismImportedPrimaries(mid: upstreamMid, low: upstreamLow, high: upstreamHigh))
        changed.inputGamutMode = .off
        changed.sdrOutputGamut = .displayP3
        changed.hdrOutputGamut = .bt2020
        changed.shoulderMode = .cInfinityRolloff
        changed.contrastFunction = .anchored
        changed.captureMode = .linearProRAW
        changed.sdrTransferFunction = .sRGB
        changed.hdrExportFormat = .jpeg
        changed.sdrExportFormat = .heic10
        for flag in [
            \PrismSettings.gamutExpansionGuard, \.lensCorrectionEnabled, \.highlightRecoveryEnabled,
            \.saveRawDNGToPhotos,
        ] {
            changed[keyPath: flag].toggle()
        }
        for number in [
            \PrismSettings.exposureEV, \.hdrPeakStops, \.compressionStrength, \.whiteClip, \.anchorIn, \.anchorOut,
            \.contrast, \.deepShadowSlider, \.highlightDefinition, \.shadowSoftness, \.highlightIntensity,
            \.shadowBrightness, \.saturation, \.highlightSaturation, \.attenuation, \.luminanceNoiseReduction,
            \.colorNoiseReduction, \.whiteBalanceTempOffset, \.whiteBalanceTintOffset, \.compressionQuality,
        ] {
            changed[keyPath: number] += 0.125
        }
        let (defaults, encoded) = (try keys(PrismSettings()), try keys(changed))
        for (key, value) in encoded {
            XCTAssertNotEqual(value, defaults[key], "Change \(key) above so this test covers it")
        }
        let decoded = try JSONDecoder().decode(PrismSettings.self, from: JSONEncoder().encode(changed))
        XCTAssertEqual(decoded, changed)
    }

    func testLegacyExportFormatMigrates() throws {
        let cases: [(legacy: String, hdr: ExportFileFormat, sdr: ExportFileFormat)] = [
            ("heic10GainMap", .heic10, .jpeg), ("jpegGainMap", .jpeg, .jpeg),
            ("heic10SDR", .heic10, .heic10), ("jpegSDR", .heic10, .jpeg),
            ("unknownFormat", .heic10, .jpeg),
        ]
        func decode(_ json: String) throws -> PrismSettings {
            try JSONDecoder().decode(PrismSettings.self, from: Data(json.utf8))
        }
        for (legacy, hdr, sdr) in cases {
            let decoded = try decode(#"{"exportFormat": "\#(legacy)", "contrast": 1.2}"#)
            XCTAssertEqual(decoded.hdrExportFormat, hdr, legacy)
            XCTAssertEqual(decoded.sdrExportFormat, sdr, legacy)
            XCTAssertEqual(decoded.contrast, 1.2, legacy)
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded))
            XCTAssertNil(try XCTUnwrap(encoded as? [String: Any])["exportFormat"], "The old key is never written")
        }

        // The new keys win over a leftover old one, which only fills in what is missing.
        let both = try decode(#"{"exportFormat": "jpegGainMap", "hdrExportFormat": "heic10"}"#)
        XCTAssertEqual(both.hdrExportFormat, .heic10)
        let partial = try decode(#"{"exportFormat": "heic10SDR", "hdrExportFormat": "jpeg"}"#)
        XCTAssertEqual(partial.hdrExportFormat, .jpeg)
        XCTAssertEqual(partial.sdrExportFormat, .heic10)
    }

    func testTonePresetsResetAttenuation() {
        var settings = PrismSettings()
        settings.attenuation = 0.8
        XCTAssertFalse(settings.matchesToneCurve(of: .prismRecommended))
        for preset in [PrismSettings.prismRecommended, .prismNeutralGrade] {
            settings.attenuation = 0.8
            settings.applyToneCurve(of: preset)
            XCTAssertEqual(settings.attenuation, 0.5)
        }
    }

    func testResettingVisualEditsKeepsCaptureAndExportChoices() {
        var settings = PrismSettings()
        settings.captureMode = .linearProRAW
        settings.sdrOutputGamut = .displayP3
        settings.hdrOutputGamut = .bt2020
        settings.sdrTransferFunction = .sRGB
        settings.hdrExportFormat = .jpeg
        settings.sdrExportFormat = .heic10
        settings.saveRawDNGToPhotos = true
        settings.compressionQuality = 0.8
        XCTAssertFalse(settings.hasVisualEdits, "Capture and export choices are not part of the look")
        let unedited = settings

        settings.flight = .punchyNeon
        settings.hdrPeakStops = 2
        settings.contrast = 1.3
        settings.whiteBalanceTempOffset = 500
        settings.colorNoiseReduction = 0.5
        XCTAssertTrue(settings.hasVisualEdits)
        settings.resetVisualEdits(to: .prismRecommended)
        XCTAssertEqual(settings, unedited)

        settings.resetVisualEdits(to: .prismNeutralGrade)
        XCTAssertTrue(settings.hasVisualEdits)
        XCTAssertTrue(settings.matchesToneCurve(of: .prismNeutralGrade))
        XCTAssertEqual(settings.captureMode, .linearProRAW)
        XCTAssertEqual(settings.hdrExportFormat, .jpeg)
        XCTAssertEqual(settings.sdrExportFormat, .heic10)
    }

    func testSettingsFromOlderBuildsGetStandardInputConditioning() {
        var old = PrismSettings()
        old.inputGamutMode = .displayP3
        old.gamutExpansionGuard = false
        old.contrast = 1.2
        let migrated = old.withStandardInputConditioning()
        XCTAssertEqual(migrated.inputGamutMode, .cieLocus)
        XCTAssertTrue(migrated.gamutExpansionGuard)
        XCTAssertEqual(migrated.contrast, 1.2)
    }

    // MARK: - Export renditions

    func testExportRangeSelectsFormatAndGainMap() {
        var settings = PrismSettings()
        XCTAssertEqual(settings.exportFileFormat(for: .hdr), .heic10)
        XCTAssertEqual(settings.exportFileFormat(for: .sdr), .jpeg)
        XCTAssertEqual(settings.defaultCaptureRange, .hdr)
        XCTAssertTrue(settings.includesHDRGainMap(for: .hdr))
        XCTAssertFalse(settings.includesHDRGainMap(for: .sdr))

        settings.hdrPeakStops = 0
        XCTAssertEqual(settings.defaultCaptureRange, .sdr)
        XCTAssertFalse(settings.includesHDRGainMap(for: .hdr))
    }

    func testExportSummaryNamesTheChosenTransfer() {
        var settings = PrismSettings()
        let metrics = HDRFrameMetrics(peakLinear: 2, peakStopsAboveSDR: 1, percentPixelsInHDR: 5)
        XCTAssertEqual(metrics.exportSummary(for: .hdr, settings: settings), "HDR (+1.00 EV · 5.0% HDR) + γ2.2 SDR")
        XCTAssertEqual(metrics.exportSummary(for: .sdr, settings: settings), "γ2.2 SDR photo")
        settings.sdrTransferFunction = .sRGB
        XCTAssertEqual(metrics.exportSummary(for: .hdr, settings: settings), "HDR (+1.00 EV · 5.0% HDR) + sRGB SDR")
        XCTAssertEqual(metrics.exportSummary(for: .sdr, settings: settings), "sRGB SDR photo")
    }

    /// Both renditions come from one grade: only HDR carries a gain map, each in its own container.
    func testOnlyHDRExportsCarryAnISOGainMap() throws {
        let width = 256
        let input = try makeTexture(
            (0..<width * 192).map { $0 % width < 128 ? SIMD4(0.18, 0.18, 0.18, 1) : SIMD4(12, 9, 6, 1) },
            width: width)
        let formats: [(hdr: ExportFileFormat, sdr: ExportFileFormat)] = [(.heic10, .jpeg), (.jpeg, .heic10)]
        for (hdrFormat, sdrFormat) in formats {
            var settings = PrismSettings()
            settings.hdrExportFormat = hdrFormat
            settings.sdrExportFormat = sdrFormat
            let hdrResult = try RAWProcessor().runDualPrismPasses(
                linearTexture: input, metadata: [:], settings: settings, range: .hdr)
            XCTAssertNotNil(hdrResult.hdrImage)
            XCTAssertGreaterThan(hdrResult.hdrMetrics.peakLinear, 1.02)
            let sdrResult = try RAWProcessor().runDualPrismPasses(
                linearTexture: input, metadata: [:], settings: settings, range: .sdr)
            XCTAssertNil(sdrResult.hdrImage, "SDR exports skip the HDR pass")
            XCTAssertEqual(sdrResult.hdrMetrics, .sdrOnly)

            try assertExport(of: hdrResult, settings: settings, range: .hdr, format: hdrFormat, hasGainMap: true)
            try assertExport(of: sdrResult, settings: settings, range: .sdr, format: sdrFormat, hasGainMap: false)
            // Even a result that does carry an HDR rendition exports as plain SDR when asked to.
            try assertExport(of: hdrResult, settings: settings, range: .sdr, format: sdrFormat, hasGainMap: false)
        }
    }

    private func assertExport(
        of result: ProcessedRAWResult, settings: PrismSettings, range: ExportDynamicRange,
        format: ExportFileFormat, hasGainMap: Bool, line: UInt = #line
    ) throws {
        let encoded = try PhotoExporter().encode(result: result, settings: settings, range: range)
        let type: UTType = format.isHEIC ? .heic : .jpeg
        XCTAssertEqual(encoded.utType, type, line: line)

        let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded.data as CFData, nil), line: line)
        XCTAssertEqual(CGImageSourceGetType(source) as String?, type.identifier, line: line)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), line: line)
        XCTAssertEqual([image.width, image.height], [256, 192], line: line)
        XCTAssertEqual(image.bitsPerComponent > 8, format.isHEIC, line: line)
        let profile = try XCTUnwrap(image.colorSpace?.copyICCData() as Data?, line: line)
        XCTAssertEqual(profile, ColorSpaceFactory.bt709Gamma22ICC.copyICCData() as Data?, line: line)

        let gainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap)
        XCTAssertEqual(gainMap != nil, hasGainMap, "\(range) \(format)", line: line)
    }

    // MARK: - Editor dock

    @MainActor
    func testEditorDockControls() {
        let settings = PrismSettings()
        XCTAssertEqual(EditorCategory.allCases.map(\.title), ["Tone", "Color", "Primaries", "RAW"])
        let controls = EditorCategory.allCases.flatMap { $0.controls(for: settings) }
        XCTAssertEqual(Set(controls).count, controls.count, "Every control lives in exactly one tab")
        XCTAssertEqual(controls.filter { $0.ruler?.commitsOnSettle == true }, [.lumaNR, .chromaNR])
    }

    /// The camera reserves `PhotosStyleEditorDock.height` for the dock, so its rows must add up to it.
    @MainActor
    func testEditorDockMatchesItsDeclaredHeight() {
        let dock = PhotosStyleEditorDock(
            settings: .constant(.prismRecommended),
            resolvedMatrices: PrismPrimaryAuthoring.resolve(.prismDefault)
        )
        let fitted = UIHostingController(rootView: dock).sizeThatFits(in: CGSize(width: 390, height: 763))
        XCTAssertEqual(fitted.height, PhotosStyleEditorDock.height)
    }

    /// Attenuation is two-sided: its default sits in the middle of the range.
    @MainActor
    func testAttenuationDialIsCenteredOnItsDefault() {
        let control = EditorControl.attenuation
        var settings = PrismSettings()
        XCTAssertTrue(EditorCategory.color.controls(for: settings).contains(control))
        for (value, progress) in [(0, -1), (0.25, -0.5), (0.5, 0), (0.75, 0.5), (1, 1)] as [(Float, Double)] {
            settings.attenuation = value
            XCTAssertEqual(control.signedProgress(in: settings), progress)
            XCTAssertEqual(control.isModified(in: settings), progress != 0)
        }
        control.reset(in: &settings)
        XCTAssertEqual(settings.attenuation, 0.5)
    }

    // MARK: - Gallery order

    private func record(secondsAgo: TimeInterval) -> CapturedPhotoRecord {
        CapturedPhotoRecord(
            id: UUID(),
            date: Date(timeIntervalSinceReferenceDate: 800_000_000 - secondsAgo),
            dngFileName: nil,
            thumbnailFileName: "thumb.jpg",
            exportedFileName: nil,
            settings: PrismSettings(),
            peakStopsAboveSDR: 0,
            percentPixelsInHDR: 0
        )
    }

    func testIndexIsNewestFirstRegardlessOfFileOrder() throws {
        let shuffled = [record(secondsAgo: 20), record(secondsAgo: 0), record(secondsAgo: 30), record(secondsAgo: 10)]
        let loaded = GalleryStore.decodeIndex(try JSONEncoder().encode(shuffled))
        XCTAssertEqual(loaded.map(\.id), [1, 3, 0, 2].map { shuffled[$0].id })
        XCTAssertEqual(shuffled.newest?.id, shuffled[1].id)
    }

    func testInsertingCaptureDeduplicatesAndStaysNewestFirst() {
        let old = record(secondsAgo: 20)
        let new = record(secondsAgo: 0)
        var records = [old]
        records.insertNewestFirst(new)
        records.insertNewestFirst(new)
        records.insertNewestFirst(old)
        XCTAssertEqual(records.map(\.id), [new.id, old.id])
    }

    // MARK: - Gallery files

    func testSavedCaptureGetsASubsampledThumbnail() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = GalleryStore(directoryURL: directory)
        XCTAssertEqual(store.loadRecords(), [])

        // Landscape pixels stored with a "rotate 90°" tag, so the upright photo is 900x1200.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 900), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 900))
        }
        let rotated = UIImage(cgImage: try XCTUnwrap(photo.cgImage), scale: 1, orientation: .right)
        let exported = try XCTUnwrap(rotated.jpegData(compressionQuality: 0.9))

        let record = try XCTUnwrap(
            store.saveCapture(
                rawDNGData: nil, exportedData: exported, fileFormat: .jpeg, settings: PrismSettings(),
                metrics: .sdrOnly))
        XCTAssertEqual(store.loadRecords().map(\.id), [record.id])
        let exportedURL = try XCTUnwrap(store.exportedFileURL(for: record))
        XCTAssertEqual(try Data(contentsOf: exportedURL), exported, "The shared file is never re-encoded")

        let cached = try XCTUnwrap(store.cachedThumbnail(for: record))
        // A second store has an empty cache, so it reads the thumbnail file.
        let loaded = await GalleryStore(directoryURL: directory).loadThumbnail(for: record)
        for thumbnail in [cached, try XCTUnwrap(loaded)] {
            XCTAssertEqual(thumbnail.cgImage?.width, 405)
            XCTAssertEqual(thumbnail.cgImage?.height, 540)
        }

        XCTAssertEqual(store.delete(ids: [record.id]), [])
        XCTAssertNil(store.cachedThumbnail(for: record))
        XCTAssertNil(store.exportedFileURL(for: record))
    }

    /// The default HDR export format. JPEG encoders reject its 10-bit thumbnails unless they are converted first.
    func testTenBitHEICGetsASubsampledThumbnail() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let color = CIColor(red: 0.8, green: 0.4, blue: 0.2)
        let photo = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 900, height: 1200))
        let exported = try PrismMetalEngine.shared.ciContext.heif10Representation(
            of: photo, colorSpace: ColorSpaceFactory.bt709Gamma22ICC)
        let saved = GalleryStore(directoryURL: directory)
            .saveCapture(
                rawDNGData: nil, exportedData: exported, fileFormat: .heic10, settings: PrismSettings(),
                metrics: .sdrOnly)
        let record = try XCTUnwrap(saved)

        let loaded = await GalleryStore(directoryURL: directory).loadThumbnail(for: record)
        let thumbnail = try XCTUnwrap(loaded?.cgImage)
        XCTAssertEqual([thumbnail.width, thumbnail.height], [405, 540])

        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(
            CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(thumbnail, in: CGRect(x: -100, y: -100, width: 270, height: 360))
        for (channel, expected) in [204, 102, 51].enumerated() {
            XCTAssertEqual(Double(pixel[channel]), Double(expected), accuracy: 3, "channel \(channel)")
        }
    }

    // MARK: - Live camera state

    func testTelemetryIgnoresInvisibleExposureChanges() {
        let shown = LiveTelemetry(iso: 100.2, shutterSeconds: 1 / 120.0)
        XCTAssertTrue(LiveTelemetry(iso: 100.9, shutterSeconds: 1 / 120.3).showsSameExposure(as: shown))
        XCTAssertFalse(LiveTelemetry(iso: 101, shutterSeconds: 1 / 120.0).showsSameExposure(as: shown))
        XCTAssertFalse(LiveTelemetry(iso: 100.2, shutterSeconds: 1 / 100.0).showsSameExposure(as: shown))
    }

    func testClearingTheFrameBoxReleasesTheCameraBuffer() throws {
        let box = LiveFrameBox()
        weak var released: CVPixelBuffer?
        try autoreleasepool {
            var created: CVPixelBuffer?
            CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &created)
            let buffer = try XCTUnwrap(created)
            box.update(pixelBuffer: buffer, isHLG10Bit: false, isFrontCamera: false)
            released = buffer
        }
        XCTAssertNotNil(box.latest())
        box.clear()
        XCTAssertNil(box.latest())
        XCTAssertNil(released)
    }

    private func makeCameraBuffer() throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        CVPixelBufferCreate(nil, 48, 64, kCVPixelFormatType_32BGRA, attributes, &created)
        return try XCTUnwrap(created)
    }

    func testFrameGenerationKeepsCountingAcrossClear() throws {
        let box = LiveFrameBox()
        XCTAssertNil(box.latest())
        let buffer = try makeCameraBuffer()
        box.update(pixelBuffer: buffer, isHLG10Bit: false, isFrontCamera: false)
        XCTAssertEqual(box.latest()?.generation, 1)
        XCTAssertEqual(box.latest()?.generation, 1, "reading must not look like a new frame")
        box.update(pixelBuffer: buffer, isHLG10Bit: false, isFrontCamera: false)
        XCTAssertEqual(box.latest()?.generation, 2, "a reused buffer still carries a new frame")

        box.clear()
        XCTAssertNil(box.latest())
        box.update(pixelBuffer: buffer, isHLG10Bit: false, isFrontCamera: false)
        XCTAssertEqual(box.latest()?.generation, 3, "the first frame after a restart must not repeat a number")
    }

    func testRestartLimiterStopsARestartLoopButRecovers() {
        var limiter = RestartLimiter()
        let start = ContinuousClock.now
        for attempt in 0..<RestartLimiter.maxRestarts {
            XCTAssertTrue(limiter.allowRestart(at: start + .seconds(attempt)))
        }
        XCTAssertFalse(limiter.allowRestart(at: start + .seconds(5)))
        // Denied attempts do not count, so the first slot frees up one window after the first restart.
        XCTAssertFalse(limiter.allowRestart(at: start + RestartLimiter.window - .milliseconds(1)))
        XCTAssertTrue(limiter.allowRestart(at: start + RestartLimiter.window))
        XCTAssertFalse(limiter.allowRestart(at: start + RestartLimiter.window))
    }

    // MARK: - Viewfinder render loop

    @MainActor
    private func makeViewfinder(
        isPaused: Bool = false
    ) -> (view: MTKView, coordinator: EDRViewfinderView.Coordinator, frames: LiveFrameBox) {
        let frames = LiveFrameBox()
        let coordinator = EDRViewfinderView.Coordinator(frameBox: frames)
        let view = MTKView(
            frame: CGRect(x: 0, y: 0, width: 48, height: 64),
            device: PrismMetalEngine.shared.device
        )
        view.colorPixelFormat = .rgba16Float
        coordinator.attach(to: view, isPaused: isPaused)
        return (view, coordinator, frames)
    }

    /// The app leaving `.active` has to stop rendering at once, and returning has to honor the pause in effect.
    @MainActor
    func testViewfinderPausesWhileTheAppIsInactive() {
        let (view, coordinator, _) = makeViewfinder()
        let center = NotificationCenter.default
        XCTAssertFalse(view.isPaused)

        for leaving in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            center.post(name: leaving, object: nil)
            XCTAssertTrue(view.isPaused)
            coordinator.setPaused(false)
            XCTAssertTrue(view.isPaused, "a SwiftUI update must not restart rendering while inactive")
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            XCTAssertFalse(view.isPaused)
        }

        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        coordinator.setPaused(true)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(view.isPaused, "the Gallery still covers the camera")
        coordinator.setPaused(false)
        XCTAssertFalse(view.isPaused)
    }

    @MainActor
    func testViewfinderFollowsNewFramesAndRedrawsAfterResuming() async throws {
        // Only a foreground app draws.
        for _ in 0..<50 where UIApplication.shared.applicationState != .active {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(UIApplication.shared.applicationState, .active)

        let (view, coordinator, frames) = makeViewfinder()
        coordinator.draw(in: view)
        XCTAssertNil(coordinator.lastDrawn, "nothing to draw without a camera frame")

        frames.update(pixelBuffer: try makeCameraBuffer(), isHLG10Bit: false, isFrontCamera: false)
        coordinator.draw(in: view)
        let first = try XCTUnwrap(coordinator.lastDrawn)
        XCTAssertEqual(first.frameGeneration, 1)
        coordinator.draw(in: view)
        XCTAssertEqual(coordinator.lastDrawn, first, "unchanged uniforms keep their version")

        frames.update(pixelBuffer: try makeCameraBuffer(), isHLG10Bit: false, isFrontCamera: false)
        coordinator.draw(in: view)
        XCTAssertEqual(coordinator.lastDrawn?.frameGeneration, 2)

        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertNil(coordinator.lastDrawn)
        coordinator.draw(in: view)
        XCTAssertNil(coordinator.lastDrawn, "an inactive app must not touch the GPU")

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        coordinator.draw(in: view)
        XCTAssertEqual(coordinator.lastDrawn?.frameGeneration, 2, "the same frame is drawn again after resuming")
        // Let the GPU finish, so its completion handlers run while the test still watches for crashes.
        try await Task.sleep(for: .milliseconds(200))
    }

    // MARK: - RAW Lab zoom

    /// A 3:4 photo in a 300×500 canvas fits as 300×400.
    private let canvas = CGSize(width: 300, height: 500)

    func testZoomKeepsTheTouchedPointInPlace() {
        let touch = CGPoint(x: 200, y: 300)
        let zoom = PhotoZoom.identity.zoomed(to: 2.5, around: touch, canvas: canvas, imageAspect: 0.75)
        XCTAssertEqual(zoom.scale, 2.5)
        // Photo point under the touch, relative to the canvas center: (touch - offset) / scale.
        XCTAssertEqual((50 - zoom.offset.width) / zoom.scale, 50, accuracy: 1e-6)
        XCTAssertEqual((50 - zoom.offset.height) / zoom.scale, 50, accuracy: 1e-6)
    }

    func testZoomAndPanStayWithinLimits() {
        let center = CGPoint(x: 150, y: 250)
        let maximum = PhotoZoom.identity.zoomed(to: 40, around: center, canvas: canvas, imageAspect: 0.75)
        XCTAssertEqual(maximum.scale, 5)
        let panned = maximum.panned(by: CGSize(width: 9999, height: -9999), canvas: canvas, imageAspect: 0.75)
        XCTAssertEqual(panned.offset.width, (1500 - 300) / 2, accuracy: 1e-6)
        XCTAssertEqual(panned.offset.height, -(2000 - 500) / 2, accuracy: 1e-6)
        XCTAssertEqual(panned.zoomed(to: 0.2, around: center, canvas: canvas, imageAspect: 0.75), .identity)

        // At 1.1× the photo is still shorter than the canvas, so it stays vertically centered.
        let slight = PhotoZoom.identity.zoomed(to: 1.1, around: center, canvas: canvas, imageAspect: 0.75)
        let nudged = slight.panned(by: CGSize(width: 0, height: 50), canvas: canvas, imageAspect: 0.75)
        XCTAssertEqual(nudged.offset.height, 0)
    }
}
