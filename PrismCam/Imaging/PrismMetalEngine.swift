import CoreImage
import Foundation
import Metal

// MARK: - HDR Metrics

struct HDRFrameMetrics: Sendable, Equatable {
    /// Peak channel value relative to SDR diffuse white (1.0).
    let peakLinear: Float
    /// Peak stops above SDR diffuse white (`log2(max(peakLinear, 1))`).
    let peakStopsAboveSDR: Float
    /// Percentage (0...100) of pixels with at least one channel exceeding SDR white (1.02).
    let percentPixelsInHDR: Float

    static let sdrOnly = HDRFrameMetrics(peakLinear: 1.0, peakStopsAboveSDR: 0.0, percentPixelsInHDR: 0.0)

    /// Describes a finished export in status messages, e.g. "Saved \(exportSummary(...))".
    func exportSummary(for range: ExportDynamicRange, settings: PrismSettings) -> String {
        let transfer = settings.sdrTransferFunction.shortLabel
        guard settings.includesHDRGainMap(for: range) else { return "\(transfer) SDR photo" }
        let hdr = String(format: "HDR (+%.2f EV · %.1f%% HDR)", peakStopsAboveSDR, percentPixelsInHDR)
        return "\(hdr) + \(transfer) SDR"
    }
}

// MARK: - Engine

/// Shared Metal compute & render engine for both full-resolution RAW processing and 60fps EDR preview.
final class PrismMetalEngine: @unchecked Sendable {
    static let shared: PrismMetalEngine = {
        do {
            return try PrismMetalEngine()
        } catch {
            fatalError("Failed to initialize PrismMetalEngine: \(error)")
        }
    }()

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let ciContext: CIContext
    private let computePipeline: MTLComputePipelineState
    private let hdrStatsPipeline: MTLComputePipelineState
    let previewRenderPipeline: MTLRenderPipelineState

    // MARK: - Errors

    enum EngineError: LocalizedError {
        case metalUnavailable
        case libraryUnavailable
        case functionNotFound(String)
        case textureAllocationFailed
        case commandBufferFailed(String)

        var errorDescription: String? {
            switch self {
            case .metalUnavailable: return "Metal GPU is unavailable on this device."
            case .libraryUnavailable: return "Failed to load PrismCam Metal shader library."
            case .functionNotFound(let name): return "Metal function '\(name)' not found."
            case .textureAllocationFailed: return "Failed to allocate GPU texture."
            case .commandBufferFailed(let msg): return "GPU execution failed: \(msg)"
            }
        }
    }

    // MARK: - Setup

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let dev = device, let queue = dev.makeCommandQueue() else {
            throw EngineError.metalUnavailable
        }
        self.device = dev
        self.commandQueue = queue

        self.ciContext = CIContext(
            mtlCommandQueue: queue,
            options: [
                .workingColorSpace: ColorSpaceFactory.extendedLinearBT709,
                .workingFormat: CIFormat.RGBAf,
                .cacheIntermediates: false,
            ]
        )

        let library = try Self.loadLibrary(device: dev)

        guard let tonemapFn = library.makeFunction(name: "prismTonemapCompute") else {
            throw EngineError.functionNotFound("prismTonemapCompute")
        }
        self.computePipeline = try dev.makeComputePipelineState(function: tonemapFn)

        guard let statsFn = library.makeFunction(name: "computeHDRStatsKernel") else {
            throw EngineError.functionNotFound("computeHDRStatsKernel")
        }
        self.hdrStatsPipeline = try dev.makeComputePipelineState(function: statsFn)

        guard let vertFn = library.makeFunction(name: "fullscreenQuadVertex"),
            let fragFn = library.makeFunction(name: "prismPreviewFragment")
        else {
            throw EngineError.functionNotFound("fullscreenQuadVertex / prismPreviewFragment")
        }
        let renderDesc = MTLRenderPipelineDescriptor()
        renderDesc.vertexFunction = vertFn
        renderDesc.fragmentFunction = fragFn
        renderDesc.colorAttachments[0].pixelFormat = .rgba16Float
        self.previewRenderPipeline = try dev.makeRenderPipelineState(descriptor: renderDesc)
    }

    /// Uses the bundle's precompiled library if there is one; otherwise compiles the bundled
    /// `PrismShaders.metal` source with IEEE-safe, precise math.
    private static func loadLibrary(device: MTLDevice) throws -> MTLLibrary {
        if let defaultLib = device.makeDefaultLibrary(),
            defaultLib.makeFunction(name: "prismTonemapCompute") != nil
        {
            return defaultLib
        }
        let shaderURL =
            Bundle.main.url(forResource: "PrismShaders", withExtension: "metal")
            ?? Bundle(for: PrismMetalEngine.self).url(forResource: "PrismShaders", withExtension: "metal")
        guard let shaderURL, let source = try? String(contentsOf: shaderURL, encoding: .utf8) else {
            throw EngineError.libraryUnavailable
        }
        let options = MTLCompileOptions()
        options.mathMode = .safe
        options.mathFloatingPointFunctions = .precise
        return try device.makeLibrary(source: source, options: options)
    }

    // MARK: - Textures

    /// - Parameter usage: Pass `[.shaderRead, .shaderWrite]` for compute-only outputs, so the GPU can pick the
    ///   most compact layout. Core Image render destinations need the default.
    func makeFloatTexture(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat = .rgba32Float,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw EngineError.textureAllocationFailed
        }
        return tex
    }

    // MARK: - Compute Passes

    /// Matches `HDRStatsResult` in `PrismShaders.metal`.
    private struct HDRStats {
        var aboveSDRCount: UInt32 = 0
        var totalCount: UInt32 = 0
        /// Peak × 10000, starting at SDR white.
        var maxPeakFixed: UInt32 = 10000

        var metrics: HDRFrameMetrics {
            let peak = max(1.0, Float(maxPeakFixed) / 10000.0)
            return HDRFrameMetrics(
                peakLinear: peak,
                peakStopsAboveSDR: max(0.0, log2f(peak)),
                percentPixelsInHDR: totalCount > 0 ? (Float(aboveSDRCount) / Float(totalCount)) * 100.0 : 0.0
            )
        }
    }

    /// SDR rendition plus, when requested, the HDR rendition and its measurements.
    struct DualPrismOutput {
        let sdrTexture: MTLTexture
        let hdrTexture: MTLTexture?
        let hdrMetrics: HDRFrameMetrics
    }

    /// Runs the exact Prism v1.1.0 tonemapper compute kernel on a linear BT.709 GPU texture.
    func runPrismCompute(
        inputTexture: MTLTexture,
        uniforms: PrismUniforms,
        outputPixelFormat: MTLPixelFormat = .rgba16Float
    ) throws -> MTLTexture {
        let outTex = try makeComputeOutput(matching: inputTexture, pixelFormat: outputPixelFormat)
        try runComputePass { enc in
            encodePrism(into: enc, input: inputTexture, output: outTex, uniforms: uniforms)
        }
        return outTex
    }

    /// Renders the SDR and optional HDR renditions of `inputTexture` and measures the HDR one, all in a
    /// single command buffer so the CPU waits for the GPU only once.
    func runDualPrismCompute(
        inputTexture: MTLTexture,
        sdrUniforms: PrismUniforms,
        hdrUniforms: PrismUniforms?,
        outputPixelFormat: MTLPixelFormat = .rgba16Float
    ) throws -> DualPrismOutput {
        let sdrTex = try makeComputeOutput(matching: inputTexture, pixelFormat: outputPixelFormat)
        guard let hdrUniforms else {
            try runComputePass { enc in
                encodePrism(into: enc, input: inputTexture, output: sdrTex, uniforms: sdrUniforms)
            }
            return DualPrismOutput(sdrTexture: sdrTex, hdrTexture: nil, hdrMetrics: .sdrOnly)
        }

        let hdrTex = try makeComputeOutput(matching: inputTexture, pixelFormat: outputPixelFormat)
        let statsBuffer = try makeHDRStatsBuffer()
        // The encoder is serial and the textures are hazard tracked, so the statistics see the finished
        // HDR rendition.
        try runComputePass { enc in
            encodePrism(into: enc, input: inputTexture, output: sdrTex, uniforms: sdrUniforms)
            encodePrism(into: enc, input: inputTexture, output: hdrTex, uniforms: hdrUniforms)
            encodeHDRStats(into: enc, texture: hdrTex, buffer: statsBuffer)
        }
        let stats = statsBuffer.contents().load(as: HDRStats.self)
        return DualPrismOutput(sdrTexture: sdrTex, hdrTexture: hdrTex, hdrMetrics: stats.metrics)
    }

    /// Measures peak HDR linear value and percentage of pixels above SDR diffuse white (1.02).
    func measureHDRMetrics(texture: MTLTexture) throws -> HDRFrameMetrics {
        let statsBuffer = try makeHDRStatsBuffer()
        try runComputePass { enc in
            encodeHDRStats(into: enc, texture: texture, buffer: statsBuffer)
        }
        return statsBuffer.contents().load(as: HDRStats.self).metrics
    }

    // MARK: - Encoding Helpers

    /// Encodes one serial compute pass, then blocks until the GPU has finished it.
    private func runComputePass(_ encode: (MTLComputeCommandEncoder) -> Void) throws {
        guard let cb = commandQueue.makeCommandBuffer(),
            let enc = cb.makeComputeCommandEncoder()
        else {
            throw EngineError.commandBufferFailed("Could not create command buffer")
        }
        encode(enc)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error {
            throw EngineError.commandBufferFailed(err.localizedDescription)
        }
    }

    private func makeComputeOutput(matching input: MTLTexture, pixelFormat: MTLPixelFormat) throws -> MTLTexture {
        try makeFloatTexture(
            width: input.width,
            height: input.height,
            pixelFormat: pixelFormat,
            usage: [.shaderRead, .shaderWrite]
        )
    }

    private func makeHDRStatsBuffer() throws -> MTLBuffer {
        var initial = HDRStats()
        let length = MemoryLayout<HDRStats>.stride
        guard let buffer = device.makeBuffer(bytes: &initial, length: length, options: .storageModeShared) else {
            throw EngineError.commandBufferFailed("Could not allocate the HDR statistics buffer")
        }
        return buffer
    }

    private func encodePrism(
        into enc: MTLComputeCommandEncoder,
        input: MTLTexture,
        output: MTLTexture,
        uniforms: PrismUniforms
    ) {
        var localUniforms = uniforms
        enc.setComputePipelineState(computePipeline)
        enc.setTexture(input, index: 0)
        enc.setTexture(output, index: 1)
        enc.setBytes(&localUniforms, length: MemoryLayout<PrismUniforms>.stride, index: 0)
        dispatch(computePipeline, on: enc, width: output.width, height: output.height)
    }

    /// The kernel samples every 4th pixel in each direction.
    private func encodeHDRStats(into enc: MTLComputeCommandEncoder, texture: MTLTexture, buffer: MTLBuffer) {
        enc.setComputePipelineState(hdrStatsPipeline)
        enc.setTexture(texture, index: 0)
        enc.setBuffer(buffer, offset: 0, index: 0)
        dispatch(hdrStatsPipeline, on: enc, width: (texture.width + 3) / 4, height: (texture.height + 3) / 4)
    }

    private func dispatch(
        _ pipeline: MTLComputePipelineState,
        on enc: MTLComputeCommandEncoder,
        width: Int,
        height: Int
    ) {
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        enc.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1)
        )
    }
}
