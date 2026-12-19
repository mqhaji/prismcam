// Ported from Prism-Primary-Tool (`authoring.js`)
// https://github.com/OopyDoopy/Prism-Primary-Tool
// Copyright (c) 2026 Jon (OopyDoopy), MIT License

import Foundation
import simd

/// Resolved 3x3 formation matrices for Prism v1.0.0.
/// All arrays are stored in row-major order (matching HLSL / authoring.js),
/// and converted to column-major `simd_float3x3` for Metal (`M * v == mul(M, v)`).
public struct PrismResolvedMatrices: Equatable, Sendable {
    public let insetRowMajor: [Double]
    public let outsetRowMajor: [Double]
    public let insetToXYZRowMajor: [Double]
    public let yWeights: [Double]
    public let boundaryToeMarginPercent: Double

    public var insetSIMD: simd_float3x3 { Self.makeSIMD(fromRowMajor: insetRowMajor) }
    public var outsetSIMD: simd_float3x3 { Self.makeSIMD(fromRowMajor: outsetRowMajor) }
    public var insetToXYZSIMD: simd_float3x3 { Self.makeSIMD(fromRowMajor: insetToXYZRowMajor) }
    public var yWeightsSIMD: SIMD3<Float> {
        SIMD3<Float>(Float(yWeights[0]), Float(yWeights[1]), Float(yWeights[2]))
    }

    public static func makeSIMD(fromRowMajor m: [Double]) -> simd_float3x3 {
        precondition(m.count == 9)
        return simd_float3x3(columns: (
            SIMD3<Float>(Float(m[0]), Float(m[3]), Float(m[6])),
            SIMD3<Float>(Float(m[1]), Float(m[4]), Float(m[7])),
            SIMD3<Float>(Float(m[2]), Float(m[5]), Float(m[8]))
        ))
    }
}

/// Faithful Swift port of Prism Primary Tool's Flight-First Oklab solver (`authoring.js`).
public enum PrismPrimaryAuthoring {

    // MARK: - Reference Constants (exact match to authoring.js & prism_standalone.hlsl)

    public static let m709ToXYZ: [Double] = [
        0.4123907993, 0.3575843394, 0.1804807884,
        0.2126390059, 0.7151686788, 0.0721923154,
        0.0193308187, 0.1191947798, 0.9505321522
    ]

    public static let identity3: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

    /// Exact Prism Default inset from prism_standalone.hlsl v1.0.0
    /// (Flight-First Oklab: gamut=bt709, strength=1, R=75%/6 deg, G=85%/-2 deg, B=78%/0 deg)
    public static let prismDefaultInset: [Double] = [
        0.7228705012322695, 0.21589735639532512, 0.061232142372405346,
        0.0853092564867603, 0.8165569898943256,  0.09813375361891409,
        0.06321717534815295, 0.1724800035633392, 0.7643028210885079
    ]

    public static let prismDefaultOutset: [Double] = [
         1.432315985, -0.364346774, -0.067969211,
        -0.139177176,  1.294197307, -0.155020130,
        -0.087061946, -0.261925217,  1.348987163
    ]

    public static let prismDefaultInsetToXYZ: [Double] = [
         0.525193347,  0.265258962,  0.160003619,
         0.198745886,  0.829186054, -0.027931941,
        -0.071656531, -0.101749899,  1.262464180
    ]

    private struct Primaries {
        let r: (Double, Double)
        let g: (Double, Double)
        let b: (Double, Double)
        let w: (Double, Double)
    }

    private static let p709 = Primaries(r: (0.640, 0.330), g: (0.300, 0.600), b: (0.150, 0.060), w: (0.3127, 0.3290))
    private static let pP3 = Primaries(r: (0.680, 0.320), g: (0.265, 0.690), b: (0.150, 0.060), w: (0.3127, 0.3290))
    private static let p2020 = Primaries(r: (0.708, 0.292), g: (0.170, 0.797), b: (0.131, 0.046), w: (0.3127, 0.3290))

    // MARK: - Cache

    private final class SolverCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cache: [String: PrismResolvedMatrices] = [:]

        func get(_ key: String) -> PrismResolvedMatrices? {
            lock.lock()
            defer { lock.unlock() }
            return cache[key]
        }

        func set(_ key: String, value: PrismResolvedMatrices) {
            lock.lock()
            defer { lock.unlock() }
            if cache.count > 64 { cache.removeAll() }
            cache[key] = value
        }
    }

    private static let solverCache = SolverCache()

    // MARK: - Public API

    /// Exact Prism Default matrices (closed form, no solver).
    private static let prismDefaultResolved: PrismResolvedMatrices = {
        let inset = prismDefaultInset
        let outset = inv3(inset) ?? prismDefaultOutset
        let insetToXYZ = m3mul(m709ToXYZ, outset)
        return PrismResolvedMatrices(
            insetRowMajor: inset,
            outsetRowMajor: outset,
            insetToXYZRowMajor: insetToXYZ,
            yWeights: Array(insetToXYZ[3..<6]),
            boundaryToeMarginPercent: boundaryToeMargin(inset)
        )
    }()

    private static func cacheKey(for flight: PrismFlightSettings) -> String {
        "\(flight.gamut.rawValue)|\(flight.strength)|\(flight.rAtten)|\(flight.rHue)|\(flight.gAtten)|\(flight.gHue)|\(flight.bAtten)|\(flight.bHue)|\(flight.importedInsetRowMajor?.description ?? "nil")"
    }

    /// Returns the matrices only when they are available without running the Oklab LM solver
    /// (exact Prism Default or a solver-cache hit). Cheap enough for the main thread; on `nil`,
    /// call `resolve(_:)` off the main thread.
    public static func cachedResolve(_ flight: PrismFlightSettings) -> PrismResolvedMatrices? {
        if flight == .prismDefault {
            return prismDefaultResolved
        }
        return solverCache.get(cacheKey(for: flight))
    }

    /// Runs `resolve(_:)` on a detached background task so a solver cache miss never blocks the caller's actor.
    public static func resolveInBackground(_ flight: PrismFlightSettings) async -> PrismResolvedMatrices {
        await Task.detached(priority: .userInitiated) {
            resolve(flight)
        }.value
    }

    /// Resolves `PrismFlightSettings` into exact inset, outset, insetToXYZ, and yWeights matrices.
    /// May run the 6×6 Levenberg–Marquardt solver on a cache miss: prefer `cachedResolve(_:)` +
    /// a background task from UI code.
    public static func resolve(_ flight: PrismFlightSettings) -> PrismResolvedMatrices {
        // Fast path for exact Prism Default
        if flight == .prismDefault {
            return prismDefaultResolved
        }

        let key = cacheKey(for: flight)
        if let cached = solverCache.get(key) {
            return cached
        }

        let baseInset: [Double]
        if let imported = flight.importedInsetRowMajor,
           imported.count == 9,
           imported.allSatisfy({ $0.isFinite }),
           let _ = inv3(imported) {
            baseInset = imported
        } else {
            baseInset = solveFlightInset(flight)
        }

        let inset = mat3Pow(baseInset, flight.strength)
        guard let outset = inv3(inset) else {
            // Fallback safely to Prism Default if near-singular
            return resolve(.prismDefault)
        }

        let insetToXYZ = m3mul(m709ToXYZ, outset)
        let resolved = PrismResolvedMatrices(
            insetRowMajor: inset,
            outsetRowMajor: outset,
            insetToXYZRowMajor: insetToXYZ,
            yWeights: Array(insetToXYZ[3..<6]),
            boundaryToeMarginPercent: boundaryToeMargin(inset)
        )
        solverCache.set(key, value: resolved)
        return resolved
    }

    /// Parses either 9 raw numbers OR a pasted `PRISM_INSET` / `PRISM_DEFAULT_INSET` block from Prism Primary Tool's "Copy HLSL".
    public static func parseInsetMatrix(from text: String) -> [Double]? {
        var source = text
        // If full HLSL snippet pasted, focus on PRISM_DEFAULT_INSET or PRISM_INSET block first
        if let range = text.range(of: #"PRISM_(?:DEFAULT_)?INSET\b[\s\S]*?(?:#define|static|;|\))"#, options: .regularExpression) {
            source = String(text[range])
        }
        let cleaned = source
            .replacingOccurrences(of: #"//[^\n]*"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[\\\[\]{}(),;]"#, with: " ", options: .regularExpression)
        let tokens = cleaned.split(whereSeparator: { $0.isWhitespace })
        var numbers: [Double] = []
        for token in tokens {
            let s = String(token)
            let stripped = s.hasSuffix("f") || s.hasSuffix("F") ? String(s.dropLast()) : s
            if let v = Double(stripped), v.isFinite {
                numbers.append(v)
                if numbers.count == 9 { break }
            }
        }
        guard numbers.count == 9, abs(det3(numbers)) >= 1e-7, inv3(numbers) != nil else {
            return nil
        }
        return numbers
    }

    // MARK: - Flight-First Oklab 6x6 Levenberg-Marquardt Solver (exact port of authoring.js)

    private static let offDiagonals = [1, 2, 3, 5, 6, 7]
    private static let axisMixes: [[Double]] = [
        [1, 0, 0], [0, 1, 0], [0, 0, 1],
        [1, 1, 0], [0, 1, 1], [1, 0, 1]
    ]

    private static func solveFlightInset(_ flight: PrismFlightSettings) -> [Double] {
        let toGamut = bt709ToGamut(flight.gamut)
        guard let to709 = inv3(toGamut) else { return prismDefaultInset }

        if flight.rAtten == 0 && flight.rHue == 0 &&
           flight.gAtten == 0 && flight.gHue == 0 &&
           flight.bAtten == 0 && flight.bHue == 0 {
            return toGamut
        }

        let axes709: [[Double]] = [
            m3v(to709, [1, 0, 0]),
            m3v(to709, [0, 1, 0]),
            m3v(to709, [0, 0, 1])
        ]
        let targets: [(atten: Double, hue: Double)] = [
            (flight.rAtten, flight.rHue),
            (flight.gAtten, flight.gHue),
            (flight.bAtten, flight.bHue)
        ]

        func formMatrix(_ t: [Double]) -> [Double] {
            [1 - t[0] - t[1], t[0], t[1],
             t[2], 1 - t[2] - t[3], t[3],
             t[4], t[5], 1 - t[4] - t[5]]
        }

        func project(_ t: [Double]) -> [Double] {
            var u = t.map { max(0.0, $0) }
            for i in stride(from: 0, to: 6, by: 2) {
                let s = u[i] + u[i + 1]
                if s > 0.65 {
                    u[i] *= 0.65 / s
                    u[i + 1] *= 0.65 / s
                }
            }
            return u
        }

        struct EvalResult {
            let inset: [Double]
            let residuals: [Double]
            let cost: Double
        }

        func evaluate(_ theta: [Double]) -> EvalResult? {
            let formation = formMatrix(theta)
            guard formation.allSatisfy({ $0.isFinite && $0 >= -1e-9 }),
                  det3(formation) >= 1e-4,
                  let invFormation = inv3(formation) else {
                return nil
            }
            let inset = m3mul(formation, toGamut)
            let outset = m3mul(to709, invFormation)
            var residuals: [Double] = []
            residuals.reserveCapacity(6)
            for k in 0..<3 {
                let axis = axes709[k]
                let sampleRGB = flightSampleRGB(inset: inset, outset: outset, axis: axis, ev: 4.0)
                let m = flightMetrics(axis: axis, sampleLab: linear709ToOklab(sampleRGB))
                residuals.append(m.attenPct - targets[k].atten)
                residuals.append(wrapDeg(m.hueDriftDeg - targets[k].hue))
            }
            let cost = residuals.reduce(0.0) { $0 + $1 * $1 }
            guard cost.isFinite else { return nil }
            return EvalResult(inset: inset, residuals: residuals, cost: cost)
        }

        var theta = project(offDiagonals.map { prismDefaultInset[$0] })
        guard var current = evaluate(theta) else {
            return m3mul(prismDefaultInset, toGamut)
        }

        var damping = 0.001
        for _ in 0..<30 where current.cost > 1e-14 {
            var columns = [[Double]](repeating: [Double](repeating: 0, count: 6), count: 6)
            for i in 0..<6 {
                var perturbed = theta
                let eps = 1e-5
                let pair = i ^ 1
                let rowSum = theta[i] + theta[pair]
                let stepDir: Double = (rowSum + eps <= 0.65) ? eps : (theta[i] >= eps ? -eps : -theta[i])
                perturbed[i] += stepDir
                if let next = evaluate(perturbed), stepDir != 0 {
                    for j in 0..<6 {
                        columns[i][j] = (next.residuals[j] - current.residuals[j]) / stepDir
                    }
                }
            }

            func dot6(_ a: [Double], _ b: [Double]) -> Double {
                var s = 0.0
                for k in 0..<6 { s += a[k] * b[k] }
                return s
            }

            var normal = [[Double]](repeating: [Double](repeating: 0, count: 6), count: 6)
            var rhs = [Double](repeating: 0, count: 6)
            for i in 0..<6 {
                rhs[i] = -dot6(columns[i], current.residuals)
                for j in 0..<6 {
                    var val = dot6(columns[i], columns[j])
                    if i == j { val += damping * max(1.0, val) }
                    normal[i][j] = val
                }
            }

            var accepted = false
            if let step = solve6(normal, rhs) {
                for alpha in [1.0, 0.5, 0.25, 0.1] {
                    let candidate = project((0..<6).map { theta[$0] + alpha * step[$0] })
                    if let next = evaluate(candidate), next.cost < current.cost {
                        theta = candidate
                        current = next
                        accepted = true
                        break
                    }
                }
            }
            if accepted {
                damping = max(1e-9, damping / 3.0)
            } else {
                damping *= 5.0
            }
        }

        return current.inset
    }

    private static func flightSampleRGB(inset: [Double], outset: [Double], axis: [Double], ev: Double) -> [Double] {
        let gain = pow(2.0, ev)
        let input = axis.map { $0 * gain }
        let formed = m3v(inset, input).map { reinhardShoulderRef($0) }
        return m3v(outset, formed)
    }

    private static func reinhardShoulderRef(_ x: Double) -> Double {
        let peak = 1.0, anchor = 0.18, clip = 100.0
        let mag = abs(x)
        if mag <= anchor { return x }
        if mag >= clip { return (x < 0 ? -1.0 : 1.0) * peak }
        let range = peak - anchor
        let length = clip - anchor
        let dist = mag - anchor
        let t = dist / length
        let q = log(2.0) * (2.0 * t - 1.0) / (t * (1.0 - t))
        let logWarp = log(dist / range) + max(q, 0.0) + log(1.0 + exp(-abs(q)))
        let logBase = max(logWarp, 0.0) + log(1.0 + exp(-abs(logWarp)))
        let reinhard = range * (1.0 - exp(-logBase))
        let startPos = dist / min(range / 16.0, length * 0.25)
        let start: Double
        if startPos >= 1.0 {
            start = 1.0
        } else if startPos <= 0.0 {
            start = 0.0
        } else {
            start = 1.0 / (1.0 + exp2((1.0 - 2.0 * startPos) / (startPos * (1.0 - startPos))))
        }
        return (x < 0 ? -1.0 : 1.0) * (anchor + dist + (reinhard - dist) * start)
    }

    private static func linear709ToOklab(_ rgb: [Double]) -> [Double] {
        let m1: [Double] = [
            0.4122214708, 0.5363325363, 0.0514459929,
            0.2119034982, 0.6806995451, 0.1073969566,
            0.0883024619, 0.2817188376, 0.6299787005
        ]
        let m2: [Double] = [
            0.2104542553,  0.7936177850, -0.0040720468,
            1.9779984951, -2.4285922050,  0.4505937099,
            0.0259040371,  0.7827717662, -0.8086757660
        ]
        let lms = m3v(m1, rgb).map { cbrt($0) }
        return m3v(m2, lms)
    }

    private static func flightMetrics(axis: [Double], sampleLab: [Double]) -> (attenPct: Double, hueDriftDeg: Double) {
        let inputLab = linear709ToOklab(axis)
        let inChroma = hypot(inputLab[1], inputLab[2])
        let outChroma = hypot(sampleLab[1], sampleLab[2])
        let atten = max(0.0, min(100.0, 100.0 * (1.0 - outChroma / inChroma)))
        let inHue = atan2(inputLab[2], inputLab[1]) * 180.0 / .pi
        let outHue = atan2(sampleLab[2], sampleLab[1]) * 180.0 / .pi
        return (atten, wrapDeg(outHue - inHue))
    }

    private static func wrapDeg(_ d: Double) -> Double {
        let r = (d + 180.0).truncatingRemainder(dividingBy: 360.0)
        return (r < 0 ? r + 360.0 : r) - 180.0
    }

    private static func boundaryToeMargin(_ inset: [Double]) -> Double {
        var minMargin = Double.infinity
        for axis in axisMixes {
            let w = m3v(inset, axis)
            let lo = min(w[0], min(w[1], w[2]))
            let hi = max(1e-12, max(w[0], max(w[1], w[2])))
            minMargin = min(minMargin, lo / hi)
        }
        return 100.0 * minMargin
    }

    // MARK: - 3x3 & 6x6 Linear Algebra Helpers

    private static func xyToXYZ(_ x: Double, _ y: Double) -> [Double] {
        let yy = abs(y) > 1e-12 ? y : (y < 0 ? -1e-12 : 1e-12)
        return [x / yy, 1.0, (1.0 - x - y) / yy]
    }

    private static func rgb2xyz(_ p: Primaries) -> [Double] {
        let r = xyToXYZ(p.r.0, p.r.1)
        let g = xyToXYZ(p.g.0, p.g.1)
        let b = xyToXYZ(p.b.0, p.b.1)
        let w = xyToXYZ(p.w.0, p.w.1)
        let dirs = [r[0], g[0], b[0], r[1], g[1], b[1], r[2], g[2], b[2]]
        guard let invDirs = inv3(dirs) else { return identity3 }
        let s = m3v(invDirs, w)
        return [
            r[0] * s[0], g[0] * s[1], b[0] * s[2],
            r[1] * s[0], g[1] * s[1], b[1] * s[2],
            r[2] * s[0], g[2] * s[1], b[2] * s[2]
        ]
    }

    private static func bt709ToGamut(_ gamut: PrismAuthoringGamut) -> [Double] {
        switch gamut {
        case .bt709: return identity3
        case .p3:
            guard let invP3 = inv3(rgb2xyz(pP3)) else { return identity3 }
            return m3mul(invP3, m709ToXYZ)
        case .bt2020:
            guard let inv2020 = inv3(rgb2xyz(p2020)) else { return identity3 }
            return m3mul(inv2020, m709ToXYZ)
        }
    }

    public static func m3v(_ m: [Double], _ v: [Double]) -> [Double] {
        [
            m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
            m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
            m[6] * v[0] + m[7] * v[1] + m[8] * v[2]
        ]
    }

    public static func m3mul(_ a: [Double], _ b: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: 9)
        for r in 0..<3 {
            for c in 0..<3 {
                var sum = 0.0
                for k in 0..<3 {
                    sum += a[r * 3 + k] * b[k * 3 + c]
                }
                out[r * 3 + c] = sum
            }
        }
        return out
    }

    public static func det3(_ m: [Double]) -> Double {
        m[0] * (m[4] * m[8] - m[5] * m[7])
        - m[1] * (m[3] * m[8] - m[5] * m[6])
        + m[2] * (m[3] * m[7] - m[4] * m[6])
    }

    public static func inv3(_ m: [Double]) -> [Double]? {
        let (a, b, c, d, e, f, g, h, i) = (m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8])
        let A = e * i - f * h
        let B = c * h - b * i
        let C = b * f - c * e
        let D = f * g - d * i
        let E = a * i - c * g
        let F = c * d - a * f
        let G = d * h - e * g
        let H = b * g - a * h
        let I = a * e - b * d
        let det = a * A + b * D + c * G
        guard det.isFinite, abs(det) >= 1e-12 else { return nil }
        return [A / det, B / det, C / det, D / det, E / det, F / det, G / det, H / det, I / det]
    }

    private static func maxAbs(_ m: [Double]) -> Double {
        m.reduce(0.0) { max($0, abs($1)) }
    }

    private static func mat3Exp(_ A: [Double]) -> [Double]? {
        let magnitude = maxAbs(A)
        guard magnitude.isFinite else { return nil }
        let s = max(0, Int(ceil(log2(max(magnitude, 1e-12)) + log2(6.0))))
        let scale = pow(2.0, Double(-s))
        let B = A.map { $0 * scale }
        var sum = identity3
        var term = identity3
        for k in 1...12 {
            term = m3mul(term, B).map { $0 / Double(k) }
            for idx in 0..<9 { sum[idx] += term[idx] }
        }
        for _ in 0..<s { sum = m3mul(sum, sum) }
        return sum.allSatisfy({ $0.isFinite }) ? sum : nil
    }

    private static func mat3Log(_ M: [Double]) -> [Double]? {
        var root = M
        var s = 0
        func distance(_ m: [Double]) -> Double {
            maxAbs((0..<9).map { m[$0] - identity3[$0] })
        }
        while distance(root) >= 0.15 {
            s += 1
            if s > 24 { return nil }
            var y = root
            var z = identity3
            var converged = false
            for _ in 0..<32 {
                guard let iy = inv3(y), let iz = inv3(z) else { return nil }
                y = (0..<9).map { (y[$0] + iz[$0]) * 0.5 }
                z = (0..<9).map { (z[$0] + iy[$0]) * 0.5 }
                let err = maxAbs((0..<9).map { m3mul(y, y)[$0] - root[$0] })
                if err < 1e-13 * max(1.0, maxAbs(root)) {
                    converged = true
                    break
                }
            }
            if !converged { return nil }
            root = y
        }
        let delta = (0..<9).map { root[$0] - identity3[$0] }
        var term = delta
        var sum = delta
        for k in 2...12 {
            term = m3mul(term, delta)
            let sign = (k % 2 == 1) ? 1.0 : -1.0
            for idx in 0..<9 { sum[idx] += term[idx] * sign / Double(k) }
        }
        let scale = pow(2.0, Double(s))
        return sum.map { $0 * scale }
    }

    private static func mat3Pow(_ M: [Double], _ t: Double) -> [Double] {
        if t == 0.0 { return identity3 }
        if t == 1.0 { return M }
        if let logM = mat3Log(M),
           let res = mat3Exp(logM.map { $0 * t }),
           res.allSatisfy({ $0.isFinite }) {
            return res
        }
        let linear = (0..<9).map { identity3[$0] + t * (M[$0] - identity3[$0]) }
        return (linear.allSatisfy({ $0.isFinite }) && abs(det3(linear)) >= 1e-7) ? linear : M
    }

    private static func solve6(_ matrix: [[Double]], _ rhs: [Double]) -> [Double]? {
        var rows = (0..<6).map { matrix[$0] + [rhs[$0]] }
        for i in 0..<6 {
            var pivot = i
            for j in (i + 1)..<6 {
                if abs(rows[j][i]) > abs(rows[pivot][i]) { pivot = j }
            }
            rows.swapAt(i, pivot)
            let div = rows[i][i]
            if abs(div) < 1e-15 { return nil }
            for k in 0..<7 { rows[i][k] /= div }
            for j in 0..<6 where j != i {
                let gain = rows[j][i]
                for k in 0..<7 { rows[j][k] -= gain * rows[i][k] }
            }
        }
        return rows.map { $0[6] }
    }
}
