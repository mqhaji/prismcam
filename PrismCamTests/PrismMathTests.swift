import XCTest
import CoreImage
import Metal
@testable import PrismCam

final class PrismMathTests: XCTestCase {

    func testPrismDefaultMatricesMatchStandaloneHLSL() {
        let resolved = PrismPrimaryAuthoring.resolve(.prismDefault)

        // Verify exact match against prism_standalone.hlsl lines 119-130
        let expectedOutset: [Double] = [
             1.432315985, -0.364346774, -0.067969211,
            -0.139177176,  1.294197307, -0.155020130,
            -0.087061946, -0.261925217,  1.348987163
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
            XCTAssertEqual(solved.insetRowMajor[i], PrismPrimaryAuthoring.prismDefaultInset[i], accuracy: 5e-4, "Solver Inset[\(i)] diverged")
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
}
