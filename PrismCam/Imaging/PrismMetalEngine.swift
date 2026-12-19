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

    func makeFloatTexture(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat = .rgba32Float
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw EngineError.textureAllocationFailed
        }
        return tex
    }

    // MARK: - Compute Passes

    /// Runs the exact Prism v1.1.0 tonemapper compute kernel on a linear BT.709 GPU texture.
    func runPrismCompute(
        inputTexture: MTLTexture,
        uniforms: PrismUniforms,
        outputPixelFormat: MTLPixelFormat = .rgba16Float
    ) throws -> MTLTexture {
        let outTex = try makeFloatTexture(
            width: inputTexture.width,
            height: inputTexture.height,
            pixelFormat: outputPixelFormat
        )
        guard let cb = commandQueue.makeCommandBuffer(),
            let enc = cb.makeComputeCommandEncoder()
        else {
            throw EngineError.commandBufferFailed("Could not create command buffer")
        }

        var localUniforms = uniforms
        enc.setComputePipelineState(computePipeline)
        enc.setTexture(inputTexture, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&localUniforms, length: MemoryLayout<PrismUniforms>.stride, index: 0)

        let w = computePipeline.threadExecutionWidth
        let h = max(1, computePipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(width: outTex.width, height: outTex.height, depth: 1)
        enc.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
        enc.endEncoding()

        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error {
            throw EngineError.commandBufferFailed(err.localizedDescription)
        }
        return outTex
    }

    /// Measures peak HDR linear value and percentage of pixels above SDR diffuse white (1.02).
    func measureHDRMetrics(texture: MTLTexture) -> HDRFrameMetrics {
        struct StatsBuffer {
            var aboveSDRCount: UInt32 = 0
            var totalCount: UInt32 = 0
            var maxPeakFixed: UInt32 = 10000
        }
        var initial = StatsBuffer()
        let length = MemoryLayout<StatsBuffer>.stride
        guard let buf = device.makeBuffer(bytes: &initial, length: length, options: .storageModeShared),
            let cb = commandQueue.makeCommandBuffer(),
            let enc = cb.makeComputeCommandEncoder()
        else {
            return .sdrOnly
        }

        let gridW = max(1, (texture.width + 3) / 4)
        let gridH = max(1, (texture.height + 3) / 4)
        enc.setComputePipelineState(hdrStatsPipeline)
        enc.setTexture(texture, index: 0)
        enc.setBuffer(buf, offset: 0, index: 0)

        let w = hdrStatsPipeline.threadExecutionWidth
        let h = max(1, hdrStatsPipeline.maxTotalThreadsPerThreadgroup / w)
        enc.dispatchThreads(
            MTLSize(width: gridW, height: gridH, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1)
        )
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        let result = buf.contents().load(as: StatsBuffer.self)
        let peak = max(1.0, Float(result.maxPeakFixed) / 10000.0)
        let pct = result.totalCount > 0 ? (Float(result.aboveSDRCount) / Float(result.totalCount)) * 100.0 : 0.0
        return HDRFrameMetrics(
            peakLinear: peak,
            peakStopsAboveSDR: max(0.0, log2f(peak)),
            percentPixelsInHDR: pct
        )
    }
}
