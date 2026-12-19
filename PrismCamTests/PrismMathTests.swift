import Metal
import XCTest
import simd

@testable import PrismCam

final class PrismMathTests: XCTestCase {

    func testPrismDefaultMatricesMatchStandaloneHLSL() {
        let resolved = PrismPrimaryAuthoring.resolve(.prismDefault)

        // Verify exact match against prism_standalone.hlsl lines 119-130
        let expectedOutset: [Double] = [
            1.432315985, -0.364346774, -0.067969211,
            -0.139177176, 1.294197307, -0.155020130,
            -0.087061946, -0.261925217, 1.348987163,
        ]
        let expectedYWeights: [Double] = [0.198745886, 0.829186054, -0.027931941]

        for i in 0..<9 {
            XCTAssertEqual(resolved.outsetRowMajor[i], expectedOutset[i], accuracy: 1e-6, "Outset[\(i)] mismatch")
        }
        for i in 0..<3 {
            XCTAssertEqual(resolved.yWeights[i], expectedYWeights[i], accuracy: 1e-6, "yWeights[\(i)] mismatch")
        }

        // Verify inset * outset == identity
        let product = PrismPrimaryAuthoring.m3mul(resolved.insetRowMajor, resolved.outsetRowMajor)
        for i in 0..<9 {
            XCTAssertEqual(product[i], PrismPrimaryAuthoring.identity3[i], accuracy: 1e-9)
        }

        // Verify boundary toe margin matches prism_standalone.hlsl comment (~8.01%)
        XCTAssertEqual(resolved.boundaryToeMarginPercent, 8.01, accuracy: 0.05)
    }

    func testFlightFirstOklabSolverConvergesToPrismDefault() {
        // Force solver (non-fast-path) by perturbing and solving back, or testing Wide P3 Filmic
        var flight = PrismFlightSettings.prismDefault
        flight.rAtten = 75.0001
        let solved = PrismPrimaryAuthoring.resolve(flight)

        for i in 0..<9 {
            XCTAssertEqual(
                solved.insetRowMajor[i],
                PrismPrimaryAuthoring.prismDefaultInset[i],
                accuracy: 5e-4,
                "Solver Inset[\(i)] diverged"
            )
        }
        // White point preservation: inset * [1,1,1] == [1,1,1]
        let white = PrismPrimaryAuthoring.m3v(solved.insetRowMajor, [1, 1, 1])
        for c in 0..<3 {
            XCTAssertEqual(white[c], 1.0, accuracy: 1e-6)
        }
    }

    func testParseHLSLMatrixImport() {
        let hlsl = """
            // PRISM_MATRICES_BEGIN
            #define PRISM_DEFAULT_INSET float3x3( \\
               0.722870501f,  0.215897356f,  0.061232142f, \\
               0.085309256f,  0.816556990f,  0.098133754f, \\
               0.063217175f,  0.172480004f,  0.764302821f)
            """
        let parsed = PrismPrimaryAuthoring.parseInsetMatrix(from: hlsl)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.count, 9)
        XCTAssertEqual(parsed?[0] ?? 0, 0.722870501, accuracy: 1e-8)
        XCTAssertEqual(parsed?[8] ?? 0, 0.764302821, accuracy: 1e-8)
    }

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

    // MARK: - Uniform ABI & settings

    func testUniformLayoutMatchesMetal() {
        XCTAssertEqual(MemoryLayout<PrismUniforms>.stride, 256)
        XCTAssertEqual(MemoryLayout<PrismUniforms>.offset(of: \.flags), 192)
        XCTAssertEqual(MemoryLayout<PrismUniforms>.offset(of: \.wbCol0), 208)
        XCTAssertEqual(MemoryLayout<PrismUniforms>.offset(of: \.wbCol2), 240)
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

    // MARK: - Editor dock

    @MainActor
    func testEditorDockControls() {
        let settings = PrismSettings()
        XCTAssertEqual(EditorCategory.allCases.map(\.title), ["Tone", "Color", "Primaries", "RAW"])
        let controls = EditorCategory.allCases.flatMap { $0.controls(for: settings) }
        XCTAssertEqual(Set(controls).count, controls.count, "Every control lives in exactly one tab")
        XCTAssertEqual(controls.filter { $0.ruler?.commitsOnSettle == true }, [.lumaNR, .chromaNR])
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
