import ARKit
import RealityKit
import Metal
import simd
import Foundation

// MARK: - SSAO Post-Process Extension
//
// Registers a Metal compute-based Screen-Space Ambient Occlusion pass
// via ARView.renderCallbacks.postProcess (requires iOS 15+).
//
// Algorithm:
//   1. ssaoCompute kernel reads the reverse-Z depth buffer, reconstructs
//      view-space geometry, and samples a 32-point hemisphere around each
//      pixel to produce an R8Unorm occlusion factor texture.
//   2. ssaoBlurAndComposite kernel depth-blurs the raw AO (5×5, edge-aware)
//      and multiplies it into the source colour, writing to targetColorTexture.
//
// Only the models are touched. The camera image passes through unchanged, and
// so does the surface a model stands on: RealityKit draws an invisible shadow
// receiver there that has depth, and grading it showed as a rectangle of
// different contrast on the real floor.
//
// On iOS < 15 this extension compiles but setupSSAO() is a no-op, so the
// rest of the app is unaffected.

extension IosARViewRealityKit {

    // MARK: - Public Entry Points (iOS-version-agnostic signatures)

    /// Call from setupEnhancedLighting(). Activates SSAO on iOS 15+.
    func setupSSAO() {
        if #available(iOS 15.0, *) {
            setupSSAOiOS15()
        } else {
            print("⚠️ SSAO: requires iOS 15+, skipping")
        }
    }

    /// Call from cleanupEnhancedLighting(). Tears down SSAO on iOS 15+.
    func cleanupSSAO() {
        if #available(iOS 15.0, *) {
            cleanupSSAOiOS15()
        }
    }

    // MARK: - iOS 15+ Implementation

    @available(iOS 15.0, *)
    private func setupSSAOiOS15() {
        // dispatchThreads needs non-uniform threadgroups (A11 GPU or newer); older
        // GPUs abort the render thread on it, so they run without the post-process pass.
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.apple4) else {
            print("⚠️ SSAO: GPU without non-uniform threadgroups, skipping")
            return
        }

        print("🎨 SSAO: setting up Metal post-process pass...")

        // Generate hemisphere sample kernel (done once)
        ssaoSampleKernel = generateSSAOSampleKernel(count: 32)

        // prepareWithDevice is called once before the first rendered frame.
        // Use it to build the MTLComputePipelineState objects (expensive).
        arView.renderCallbacks.prepareWithDevice = { [weak self] device in
            guard let self = self else { return }
            self.prepareSSAOPipelines(device: device)
        }

        // postProcess is called every frame after RealityKit finishes rendering.
        arView.renderCallbacks.postProcess = { [weak self] context in
            guard let self = self, self.ssaoEnabled else { return }
            self.applySSAOPostProcess(context: context)
        }

        ssaoGroundSubscription = arView.scene.subscribe(to: SceneEvents.Update.self) { [weak self] _ in
            self?.refreshSSAOGround()
        }

        ssaoEnabled = true
        print("✅ SSAO: renderCallbacks registered (prepareWithDevice + postProcess)")
    }

    @available(iOS 15.0, *)
    private func cleanupSSAOiOS15() {
        // Unregister callbacks so they don't fire after disposal
        arView.renderCallbacks.prepareWithDevice = nil
        arView.renderCallbacks.postProcess = nil
        ssaoGroundSubscription?.cancel()
        ssaoGroundSubscription = nil

        ssaoEnabled = false
        ssaoComputePipeline = nil
        ssaoBlurCompositePipeline = nil
        ssaoTexture = nil
        ssaoSampleKernel = []
        bloomExtractPipeline = nil
        bloomBlurHPipeline   = nil
        bloomBlurVPipeline   = nil
        bloomHalfTex1 = nil
        bloomHalfTex2 = nil
        print("🧹 SSAO: pipelines and callbacks cleared")
    }

    // MARK: - Ground under the models

    /// The world heights models stand at, and the row of the camera transform
    /// that turns a view-space point into its world height.
    private func refreshSSAOGround() {
        let cameraToWorld = arView.cameraTransform.matrix
        let upRow = SIMD4<Float>(cameraToWorld.columns.0.y, cameraToWorld.columns.1.y,
                                 cameraToWorld.columns.2.y, cameraToWorld.columns.3.y)

        // The receiver lies under the model: at its origin, or at its lowest point
        // when the file's origin is not at its base.
        var heights: [Float] = []
        for entity in entityCollection.values {
            for y in [entity.position(relativeTo: nil).y, entity.visualBounds(relativeTo: nil).min.y]
            where y.isFinite && heights.count < kSSAOGroundHeightCount
                && !heights.contains(where: { abs($0 - y) < 0.002 }) {
                heights.append(y)
            }
        }

        ssaoGroundLock.lock()
        ssaoGroundUpRow = upRow
        ssaoGroundHeights = heights
        ssaoGroundLock.unlock()
    }

    // MARK: - Pipeline Setup

    private func prepareSSAOPipelines(device: MTLDevice) {
        print("🎨 SSAO: building MTLComputePipelineState objects...")

        // Locate the Metal library that contains our SSAO kernels.
        // In CocoaPods static framework builds the library lives inside the pod bundle,
        // NOT in the app's main bundle. Try several locations in order.
        guard let library = findMetalLibrary(device: device) else {
            print("❌ SSAO: could not locate Metal library — SSAO disabled")
            return
        }

        guard let computeFn = library.makeFunction(name: "ssaoCompute") else {
            print("❌ SSAO: 'ssaoCompute' function not found in Metal library")
            return
        }
        guard let blurFn = library.makeFunction(name: "ssaoBlurAndComposite") else {
            print("❌ SSAO: 'ssaoBlurAndComposite' function not found in Metal library")
            return
        }

        do {
            ssaoComputePipeline = try device.makeComputePipelineState(function: computeFn)
            ssaoBlurCompositePipeline = try device.makeComputePipelineState(function: blurFn)
            print("✅ SSAO: both compute pipelines created successfully")
        } catch {
            ssaoComputePipeline = nil
            ssaoBlurCompositePipeline = nil
            print("❌ SSAO: pipeline creation failed: \(error.localizedDescription)")
        }

        // --- Bloom pipelines ---
        for name in ["bloomExtract", "bloomBlurH", "bloomBlurV"] {
            guard let fn = library.makeFunction(name: name) else {
                print("❌ Bloom: '\(name)' not found in Metal library")
                continue
            }
            do {
                let ps = try device.makeComputePipelineState(function: fn)
                switch name {
                case "bloomExtract": bloomExtractPipeline = ps
                case "bloomBlurH":   bloomBlurHPipeline   = ps
                case "bloomBlurV":   bloomBlurVPipeline   = ps
                default: break
                }
            } catch {
                print("❌ Bloom: pipeline '\(name)' failed: \(error.localizedDescription)")
            }
        }
        if bloomExtractPipeline != nil && bloomBlurHPipeline != nil && bloomBlurVPipeline != nil {
            print("✅ Bloom: all three compute pipelines created")
        }
    }

    /// Returns the Metal library containing `ssaoCompute` and `ssaoBlurAndComposite`.
    ///
    /// Strategy:
    ///   1. Pre-compiled default.metallib in the class / plugin bundle (fastest; present when
    ///      the Xcode Metal Toolchain is installed and the pod builds .metal sources).
    ///   2. **Runtime compilation from the embedded Metal source string** — always works,
    ///      requires no Xcode Metal Toolchain on the developer's machine.
    private func findMetalLibrary(device: MTLDevice) -> MTLLibrary? {
        // 1. Class bundle (set by CocoaPods static framework when .metal files compiled)
        //    makeDefaultLibrary(bundle:) throws and returns non-optional; use try?
        if let lib = try? device.makeDefaultLibrary(bundle: Bundle(for: IosARViewRealityKit.self)) {
            return lib
        }

        // 2. System default library (monolithic / non-CocoaPods builds)
        if let lib = device.makeDefaultLibrary() { return lib }

        // 3. Exhaustive bundle search for a pre-compiled .metallib
        for bundle in Bundle.allBundles {
            if let path = bundle.path(forResource: "default", ofType: "metallib"),
               let lib = try? device.makeLibrary(URL: URL(fileURLWithPath: path)) {
                print("💡 SSAO: found pre-compiled metallib in bundle: \(bundle.bundlePath)")
                return lib
            }
        }

        // 4. Runtime compilation from embedded source string.
        //    The Metal source is compiled on-device (no Xcode toolchain needed).
        //    Takes ~50-200 ms on first call; result is cached in the pipeline state objects.
        print("💡 SSAO: no pre-compiled metallib found — compiling from embedded source...")
        let options = MTLCompileOptions()
        options.languageVersion = .version2_1
        do {
            let lib = try device.makeLibrary(source: kSSAOMetalSource, options: options)
            print("✅ SSAO: runtime Metal compilation succeeded")
            return lib
        } catch {
            print("❌ SSAO: runtime Metal compilation failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Per-Frame Post-Process

    @available(iOS 15.0, *)
    private func applySSAOPostProcess(context: ARView.PostProcessContext) {
        guard let computePipeline = ssaoComputePipeline,
              let blurPipeline    = ssaoBlurCompositePipeline else { return }

        let colorTex = context.sourceColorTexture
        let depthTex = context.sourceDepthTexture
        let targetTex = context.targetColorTexture
        let cmdBuf   = context.commandBuffer

        let W = colorTex.width
        let H = colorTex.height

        // --- Lazily create/recreate the intermediate R8Unorm SSAO texture ---
        if ssaoTexture == nil || ssaoTexture!.width != W || ssaoTexture!.height != H {
            let device = cmdBuf.device  // MTLCommandBuffer.device is non-optional
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r8Unorm,
                width: W, height: H,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .private
            ssaoTexture = device.makeTexture(descriptor: desc)
        }
        guard let ssaoTex = ssaoTexture else { return }

        // --- Lazily create/recreate half-res bloom ping-pong textures ---
        let bW = max(W / 2, 1)
        let bH = max(H / 2, 1)
        if bloomHalfTex1 == nil || bloomHalfTex1!.width != bW || bloomHalfTex1!.height != bH {
            let device = cmdBuf.device
            let bd = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: colorTex.pixelFormat,
                width: bW, height: bH, mipmapped: false
            )
            bd.usage = [.shaderRead, .shaderWrite]
            bd.storageMode = .private
            bloomHalfTex1 = device.makeTexture(descriptor: bd)
            bloomHalfTex2 = device.makeTexture(descriptor: bd)
        }
        let bloomFinalTex: MTLTexture? = bloomHalfTex1  // final blurred bloom (may be nil if alloc failed)

        // --- Build SSAOScalarParams ---
        var scalarParams = SSAOScalarParams(
            screenSize: SIMD2<Float>(Float(W), Float(H)),
            radius:      0.025,   // 2.5 cm — tight crevice detail; floor lift handles contrast
            bias:        0.012,   // 12 mm — stable normals allow larger bias; kills residual flat-surface speckling
            intensity:   1.0,     // linear; composite floor lift provides perceptual contrast
            sampleCount: 32,
            pad:         .zero
        )

        // --- Projection and inverse projection ---
        var projMatrix    = context.projection
        var invProjMatrix = simd_inverse(context.projection)

        // --- Ground under the models (see refreshSSAOGround) ---
        ssaoGroundLock.lock()
        let groundUpRow = ssaoGroundUpRow
        let groundHeights = ssaoGroundHeights
        ssaoGroundLock.unlock()
        var paddedHeights = groundHeights + [Float](repeating: 0, count: kSSAOGroundHeightCount - groundHeights.count)
        var groundParams = SSAOGroundParams(
            invProj:   invProjMatrix,
            upRow:     groundUpRow,
            heightsA:  SIMD4<Float>(paddedHeights[0], paddedHeights[1], paddedHeights[2], paddedHeights[3]),
            heightsB:  SIMD4<Float>(paddedHeights[4], paddedHeights[5], paddedHeights[6], paddedHeights[7]),
            count:     Int32(groundHeights.count),
            tolerance: 0.012,   // 12 mm either side of the surface
            pad:       .zero
        )

        // --- Sample kernel: flat array of SIMD4<Float> ---
        var kernel = ssaoSampleKernel  // [SIMD4<Float>], 32 elements

        let threadGroupSize = MTLSize(width: 8, height: 8, depth: 1)
        let threadGridSize  = MTLSize(width: W, height: H, depth: 1)

        // ---------------------------------------------------------------
        // Pass 1 — ssaoCompute: depthTex → ssaoTex
        // ---------------------------------------------------------------
        if let encoder = cmdBuf.makeComputeCommandEncoder() {
            encoder.label = "SSAO_Compute"
            encoder.setComputePipelineState(computePipeline)

            encoder.setTexture(depthTex, index: 0)
            encoder.setTexture(ssaoTex,  index: 1)

            encoder.setBytes(&projMatrix,    length: MemoryLayout<simd_float4x4>.stride, index: 0)
            encoder.setBytes(&invProjMatrix, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            encoder.setBytes(&kernel,        length: MemoryLayout<SIMD4<Float>>.stride * kernel.count,
                             index: 2)
            encoder.setBytes(&scalarParams,  length: MemoryLayout<SSAOScalarParams>.stride, index: 3)

            encoder.dispatchThreads(threadGridSize, threadsPerThreadgroup: threadGroupSize)
            encoder.endEncoding()
        }

        // ---------------------------------------------------------------
        // Pass 2a-c — Bloom: colorTex → bloomHalfTex1 (extract) → bloomHalfTex2 (blurH) → bloomHalfTex1 (blurV)
        // ---------------------------------------------------------------
        let bloomGridSize = MTLSize(width: bW, height: bH, depth: 1)
        if let ep = bloomExtractPipeline, let bh = bloomBlurHPipeline, let bv = bloomBlurVPipeline,
           let bt1 = bloomHalfTex1, let bt2 = bloomHalfTex2 {

            // Extract bright pixels at half resolution
            if let encoder = cmdBuf.makeComputeCommandEncoder() {
                encoder.label = "Bloom_Extract"
                encoder.setComputePipelineState(ep)
                encoder.setTexture(colorTex, index: 0)
                encoder.setTexture(bt1,      index: 1)
                encoder.dispatchThreads(bloomGridSize, threadsPerThreadgroup: threadGroupSize)
                encoder.endEncoding()
            }

            // Horizontal Gaussian blur (bt1 → bt2)
            if let encoder = cmdBuf.makeComputeCommandEncoder() {
                encoder.label = "Bloom_BlurH"
                encoder.setComputePipelineState(bh)
                encoder.setTexture(bt1, index: 0)
                encoder.setTexture(bt2, index: 1)
                encoder.dispatchThreads(bloomGridSize, threadsPerThreadgroup: threadGroupSize)
                encoder.endEncoding()
            }

            // Vertical Gaussian blur (bt2 → bt1): final bloom in bt1
            if let encoder = cmdBuf.makeComputeCommandEncoder() {
                encoder.label = "Bloom_BlurV"
                encoder.setComputePipelineState(bv)
                encoder.setTexture(bt2, index: 0)
                encoder.setTexture(bt1, index: 1)
                encoder.dispatchThreads(bloomGridSize, threadsPerThreadgroup: threadGroupSize)
                encoder.endEncoding()
            }
        }

        // ---------------------------------------------------------------
        // Pass 2 — ssaoBlurAndComposite: ssaoTex + colorTex + bloomTex → targetTex
        // ---------------------------------------------------------------
        if let encoder = cmdBuf.makeComputeCommandEncoder() {
            encoder.label = "SSAO_Blur_Composite"
            encoder.setComputePipelineState(blurPipeline)

            encoder.setTexture(ssaoTex,      index: 0)
            encoder.setTexture(colorTex,     index: 1)
            encoder.setTexture(targetTex,    index: 2)
            encoder.setTexture(depthTex,     index: 3)
            encoder.setTexture(bloomFinalTex ?? bloomHalfTex1, index: 4)  // nil-safe: kernel clamps to 0 if black
            encoder.setBytes(&groundParams, length: MemoryLayout<SSAOGroundParams>.stride, index: 0)

            encoder.dispatchThreads(threadGridSize, threadsPerThreadgroup: threadGroupSize)
            encoder.endEncoding()
        }
    }

    // MARK: - Hemisphere Sample Kernel Generation

    /// Generates `count` (≤ 32) hemisphere sample vectors stored as SIMD4<Float>.
    /// Points are distributed so more samples cluster near the origin
    /// (z > 0, in tangent space), giving fine contact-shadow detail.
    func generateSSAOSampleKernel(count: Int) -> [SIMD4<Float>] {
        var samples = [SIMD4<Float>]()
        samples.reserveCapacity(count)

        // Simple LCG for reproducible pseudo-random numbers (no seeding needed,
        // the same kernel is reused every frame).
        var seed: UInt32 = 12345
        func rand01() -> Float {
            seed = seed &* 1664525 &+ 1013904223
            return Float(seed >> 8) / Float(1 << 24)
        }

        for i in 0..<count {
            // Random direction in the upper hemisphere (z > 0 = toward surface normal)
            var sample = SIMD3<Float>(
                rand01() * 2.0 - 1.0,   // x ∈ [-1, 1]
                rand01() * 2.0 - 1.0,   // y ∈ [-1, 1]
                rand01()                 // z ∈ [0, 1] — upper hemisphere only
            )
            sample = normalize(sample)
            sample *= rand01()           // random distance within sphere

            // Accelerating interpolation: more samples near the origin
            let scale = Float(i) / Float(count)
            let accel = 0.1 + 0.9 * scale * scale  // lerp(0.1 → 1.0) with quadratic bias
            sample *= accel

            samples.append(SIMD4<Float>(sample.x, sample.y, sample.z, 0.0))
        }

        return samples
    }
}

// MARK: - SSAOScalarParams (must match Metal struct layout byte-for-byte)

/// Mirror of `SSAOScalarParams` in the embedded Metal source.
/// Total: 8 + 4 + 4 + 4 + 4 + 8 = 32 bytes (naturally aligned).
struct SSAOScalarParams {
    var screenSize:  SIMD2<Float>   // 8 bytes  — float(width), float(height)
    var radius:      Float          // 4 bytes  — sampling radius (metres)
    var bias:        Float          // 4 bytes  — depth bias vs self-occlusion
    var intensity:   Float          // 4 bytes  — power exponent on final AO
    var sampleCount: Int32          // 4 bytes  — number of hemisphere samples
    var pad:         SIMD2<Float>   // 8 bytes  — alignment padding
}

// MARK: - SSAOGroundParams (must match Metal struct layout byte-for-byte)

let kSSAOGroundHeightCount = 8

/// Mirror of `SSAOGroundParams` in the embedded Metal source.
/// Total: 64 + 16 + 16 + 16 + 4 + 4 + 8 = 128 bytes.
struct SSAOGroundParams {
    var invProj:   simd_float4x4   // 64 bytes — clip → view
    var upRow:     SIMD4<Float>    // 16 bytes — world height of a view point p = dot(xyz, p) + w
    var heightsA:  SIMD4<Float>    // 16 bytes — world heights models stand at, first four
    var heightsB:  SIMD4<Float>    // 16 bytes — the next four
    var count:     Int32           // 4 bytes  — how many heights are set
    var tolerance: Float           // 4 bytes  — metres either side of a height
    var pad:       SIMD2<Float>    // 8 bytes  — alignment padding
}

// MARK: - Embedded Metal Source

/// The Metal shader source for SSAO, embedded so it can be compiled at runtime
/// via `device.makeLibrary(source:options:)` without requiring the Xcode Metal Toolchain.
private let kSSAOMetalSource: String = #"""
#include <metal_stdlib>
using namespace metal;

struct SSAOScalarParams {
    float2 screenSize;
    float  radius;
    float  bias;
    float  intensity;
    int    sampleCount;
    float2 pad;
};

struct SSAOGroundParams {
    float4x4 invProj;
    float4   upRow;
    float4   heightsA;
    float4   heightsB;
    int      count;
    float    tolerance;
    float2   pad;
};

// 4×4 baked TBN rotation table: 16 unit vectors spread evenly around the circle
// (every 22.5°, shuffled). Adjacent pixels share nearby rotations within the same
// 4×4 tile, so a Gaussian blur can clean up the stochastic pattern without needing
// a per-pixel hash that produces spatially-uncorrelated (fragmented) results.
constant float2 kNoise[16] = {
    float2( 0.9239f,  0.3827f), float2(-0.3827f,  0.9239f),
    float2(-0.9239f, -0.3827f), float2( 0.3827f, -0.9239f),
    float2( 0.7071f,  0.7071f), float2(-0.7071f,  0.7071f),
    float2(-0.7071f, -0.7071f), float2( 0.7071f, -0.7071f),
    float2( 1.0000f,  0.0000f), float2( 0.0000f,  1.0000f),
    float2(-1.0000f,  0.0000f), float2( 0.0000f, -1.0000f),
    float2( 0.3827f,  0.9239f), float2(-0.9239f,  0.3827f),
    float2(-0.3827f, -0.9239f), float2( 0.9239f, -0.3827f)
};

// ACES filmic tone mapping (Narkowicz 2015 approximation).
// Filament applies this by default; RealityKit does not. Adding it here
// lifts shadow detail, compresses highlights gracefully, and adds the
// punchy midtone contrast that makes Android rendering look richer.
static inline float3 ACESFilm(float3 x) {
    float a = 2.51f;
    float b = 0.03f;
    float c = 2.43f;
    float d = 0.59f;
    float e = 0.14f;
    return saturate((x * (a * x + b)) / (x * (c * x + d) + e));
}

static inline float3 viewPosFromDepth(float depth, float2 ndc, constant float4x4& invProj) {
    float4 clipPos = float4(ndc.x, ndc.y, depth, 1.0f);
    float4 viewPos = invProj * clipPos;
    return viewPos.xyz / viewPos.w;
}

static inline float2 pixelToNDC(float2 pixelCenter, float2 screenSize) {
    return float2(
        (pixelCenter.x / screenSize.x) * 2.0f - 1.0f,
        1.0f - (pixelCenter.y / screenSize.y) * 2.0f
    );
}

kernel void ssaoCompute(
    texture2d<float, access::read>  depthTex   [[ texture(0) ]],
    texture2d<float, access::write> ssaoOut    [[ texture(1) ]],
    constant float4x4&              proj       [[ buffer(0) ]],
    constant float4x4&              invProj    [[ buffer(1) ]],
    constant float4*                sampleKernel [[ buffer(2) ]],
    constant SSAOScalarParams&      params     [[ buffer(3) ]],
    uint2                           gid        [[ thread_position_in_grid ]])
{
    uint W = depthTex.get_width();
    uint H = depthTex.get_height();
    if (gid.x >= W || gid.y >= H) { ssaoOut.write(float4(1.0f), gid); return; }

    float depth = depthTex.read(gid).r;
    if (depth <= 0.001f) { ssaoOut.write(float4(1.0f), gid); return; }

    float2 sz     = float2(float(W), float(H));
    float2 ndc    = pixelToNDC(float2(gid) + 0.5f, sz);
    float3 origin = viewPosFromDepth(depth, ndc, invProj);

    // Symmetric 4-point, 2-pixel-wide normal estimation.
    // Using a wider baseline (±2 px) and averaging opposite-side differences
    // reduces per-pixel variance ~4× vs. the previous 1-sided 1-pixel cross product,
    // eliminating the quantization-noise speckle pattern on flat surfaces.
    uint2 pR2 = uint2(min(gid.x + 2u, W - 1u), gid.y);
    uint2 pL2 = uint2(gid.x >= 2u ? gid.x - 2u : 0u, gid.y);
    uint2 pD2 = uint2(gid.x, min(gid.y + 2u, H - 1u));
    uint2 pU2 = uint2(gid.x, gid.y >= 2u ? gid.y - 2u : 0u);

    float dR = depthTex.read(pR2).r; float dL = depthTex.read(pL2).r;
    float dD = depthTex.read(pD2).r; float dU = depthTex.read(pU2).r;

    float3 posR = viewPosFromDepth(dR > 0.001f ? dR : depth,
                                   pixelToNDC(float2(pR2) + 0.5f, sz), invProj);
    float3 posL = viewPosFromDepth(dL > 0.001f ? dL : depth,
                                   pixelToNDC(float2(pL2) + 0.5f, sz), invProj);
    float3 posD = viewPosFromDepth(dD > 0.001f ? dD : depth,
                                   pixelToNDC(float2(pD2) + 0.5f, sz), invProj);
    float3 posU = viewPosFromDepth(dU > 0.001f ? dU : depth,
                                   pixelToNDC(float2(pU2) + 0.5f, sz), invProj);

    float3 normal = normalize(cross(posD - posU, posR - posL));
    if (normal.z > 0.0f) normal = -normal;

    float2 rvec      = kNoise[(gid.x % 4u) + (gid.y % 4u) * 4u];
    float3 randVec   = normalize(float3(rvec.x, rvec.y, 0.0f));
    float3 tangent   = normalize(randVec - normal * dot(randVec, normal));
    float3 bitangent = cross(normal, tangent);
    float3x3 TBN     = float3x3(tangent, bitangent, normal);

    int   n          = min(params.sampleCount, 32);
    float occlusion  = 0.0f;

    for (int i = 0; i < n; ++i) {
        float3 sampleVec = TBN * sampleKernel[i].xyz;
        float3 samplePos = origin + sampleVec * params.radius;

        float4 clip = proj * float4(samplePos, 1.0f);
        clip.xyz /= clip.w;

        if (clip.x < -1.0f || clip.x > 1.0f || clip.y < -1.0f || clip.y > 1.0f) continue;

        float2 sUV = float2((clip.x + 1.0f) * 0.5f, (1.0f - clip.y) * 0.5f);
        uint2  sPx = clamp(uint2(uint(sUV.x * float(W)), uint(sUV.y * float(H))),
                           uint2(0), uint2(W - 1, H - 1));

        float sampledDepth = depthTex.read(sPx).r;
        if (sampledDepth <= 0.001f) continue;

        float2 sNDC          = pixelToNDC(float2(sPx) + 0.5f, sz);
        float3 sampledViewPos = viewPosFromDepth(sampledDepth, sNDC, invProj);

        float rangeCheck = smoothstep(0.0f, 1.0f,
                                      params.radius / max(abs(origin.z - sampledViewPos.z), 0.0001f));
        if (sampledViewPos.z >= samplePos.z + params.bias) {
            occlusion += rangeCheck;
        }
    }

    occlusion    /= float(n);
    float aoValue = pow(clamp(1.0f - occlusion, 0.0f, 1.0f), params.intensity);
    ssaoOut.write(float4(aoValue, aoValue, aoValue, 1.0f), gid);
}

// True for a pixel of the surface a model stands on: RealityKit's invisible
// shadow receiver has depth there, but what the pixel shows is the real floor.
static inline bool isGroundUnderModel(float depth, float2 ndc, constant SSAOGroundParams& ground) {
    float3 viewPos = viewPosFromDepth(depth, ndc, ground.invProj);
    float  height  = dot(ground.upRow.xyz, viewPos) + ground.upRow.w;
    for (int i = 0; i < ground.count; ++i) {
        float surface = i < 4 ? ground.heightsA[i] : ground.heightsB[i - 4];
        if (abs(height - surface) < ground.tolerance) return true;
    }
    return false;
}

kernel void ssaoBlurAndComposite(
    texture2d<float, access::read>  ssaoTex   [[ texture(0) ]],
    texture2d<float, access::read>  colorTex  [[ texture(1) ]],
    texture2d<float, access::write> targetTex [[ texture(2) ]],
    texture2d<float, access::read>  depthTex  [[ texture(3) ]],
    texture2d<float, access::read>  bloomTex  [[ texture(4) ]],
    constant SSAOGroundParams&      ground    [[ buffer(0) ]],
    uint2                           gid       [[ thread_position_in_grid ]])
{
    uint W = colorTex.get_width();
    uint H = colorTex.get_height();
    if (gid.x >= W || gid.y >= H) return;

    float4 color       = colorTex.read(gid);
    float  centerDepth = depthTex.read(gid).r;

    // --- AO + contrast lift: only for pixels of a model ---
    // Everything else is the real world and is written back as it came: the
    // camera image (no depth) and the surface under a model (receiver depth).
    float2 ndc = pixelToNDC(float2(gid) + 0.5f, float2(float(W), float(H)));
    if (centerDepth > 0.001f && !isGroundUnderModel(centerDepth, ndc, ground)) {
        // 7×7 depth-aware Gaussian bilateral blur (sigma = 2.0).
        float aoSum     = 0.0f;
        float weightSum = 0.0f;
        const int   R            = 3;
        const float kDepthThresh = 0.005f;
        const float kSigma2      = 8.0f;

        for (int dy = -R; dy <= R; ++dy) {
            for (int dx = -R; dx <= R; ++dx) {
                int sx = int(gid.x) + dx;
                int sy = int(gid.y) + dy;
                if (sx < 0 || sy < 0 || sx >= int(W) || sy >= int(H)) continue;
                uint2 nc = uint2(sx, sy);
                float nd = depthTex.read(nc).r;
                if (abs(centerDepth - nd) > kDepthThresh) continue;
                float gw  = exp(-float(dx*dx + dy*dy) / kSigma2);
                aoSum     += ssaoTex.read(nc).r * gw;
                weightSum += gw;
            }
        }

        float ao_raw = (weightSum > 0.0f) ? (aoSum / weightSum) : ssaoTex.read(gid).r;

        // Raise floor to 0.22: contacts/crevices stay shadowed but flat lit surfaces
        // are barely affected, reducing SSAO visibility on bright materials.
        const float kMinAO = 0.22f;
        float ao = ao_raw * (1.0f - kMinAO) + kMinAO;
        color.rgb *= ao;

        // ---- Model-surface gate ----
        // ao_raw ≈ 1.0  → virtual ground plane (depth > 0.001 but no model above it)
        // ao_raw < 0.92 → actual model surface (geometry with self-occlusion neighbours)
        //
        // We apply contrast/saturation/bloom ONLY to model surfaces.
        // Ground-plane virtual pixels get the same 30% ACES as camera pixels so
        // there is no visible seam regardless of scene brightness.
        float surfaceWeight = 1.0f - smoothstep(0.88f, 0.96f, ao_raw);

        // --- Colour-neutral contrast lift for virtual pixels ---
        float luma = dot(color.rgb, float3(0.2126f, 0.7152f, 0.0722f));
        if (luma > 0.001f) {
            float scale = pow(luma, 0.88f) / luma;
            color.rgb = mix(color.rgb, color.rgb * scale, surfaceWeight);
        }

        // --- Saturation boost (model surfaces only) ---
        const float kSatBoost = 1.25f;
        float newLuma = dot(color.rgb, float3(0.2126f, 0.7152f, 0.0722f));
        float3 saturated = clamp(mix(float3(newLuma), color.rgb, kSatBoost), 0.0f, 1.0f);
        color.rgb = mix(color.rgb, saturated, surfaceWeight);

        // --- Camera-grade ACES for ground-plane virtual pixels (makes them match passthrough) ---
        float3 acesGroundBlend = mix(color.rgb, ACESFilm(color.rgb), 0.3f);
        color.rgb = mix(acesGroundBlend, color.rgb, surfaceWeight);

        // --- Bloom additive composite (model surfaces only, ao_raw-gated) ---
        const float kBloomStrength = 0.18f;
        float4 bloom = bloomTex.read(gid / 2);
        color.rgb = min(color.rgb + bloom.rgb * (kBloomStrength * surfaceWeight), 1.0f);
    }

    targetTex.write(color, gid);
}

// =============================================================================
// Bloom kernels (Filament-style Gaussian bloom)
// =============================================================================

/// bloomExtract — half-resolution bright-pass filter.
/// Averages a 2×2 box from full-res colour into the half-res bloom texture,
/// then keeps only pixels above kBloomThreshold (smooth knee to avoid a hard cut).
kernel void bloomExtract(
    texture2d<float, access::read>  colorTex  [[ texture(0) ]],
    texture2d<float, access::write> bloomTex  [[ texture(1) ]],
    uint2                           gid       [[ thread_position_in_grid ]])
{
    uint bW = bloomTex.get_width();
    uint bH = bloomTex.get_height();
    if (gid.x >= bW || gid.y >= bH) return;

    // 2×2 box downsample
    uint cW = colorTex.get_width();
    uint cH = colorTex.get_height();
    uint2 src = gid * 2;
    float4 c00 = colorTex.read(uint2(min(src.x,   cW-1), min(src.y,   cH-1)));
    float4 c10 = colorTex.read(uint2(min(src.x+1, cW-1), min(src.y,   cH-1)));
    float4 c01 = colorTex.read(uint2(min(src.x,   cW-1), min(src.y+1, cH-1)));
    float4 c11 = colorTex.read(uint2(min(src.x+1, cW-1), min(src.y+1, cH-1)));
    float4 avg = (c00 + c10 + c01 + c11) * 0.25f;

    // Threshold with smooth knee — same curve Filament uses.
    const float kThreshold = 0.75f;
    const float kKnee      = 0.05f;
    float luma       = dot(avg.rgb, float3(0.2126f, 0.7152f, 0.0722f));
    float brightness = max(luma - kThreshold, 0.0f);
    float knee       = smoothstep(0.0f, kKnee, brightness);
    bloomTex.write(float4(avg.rgb * knee, avg.a), gid);
}

/// bloomBlurH — horizontal 9-tap Gaussian (σ=2.0) on the half-res bloom texture.
kernel void bloomBlurH(
    texture2d<float, access::read>  srcTex  [[ texture(0) ]],
    texture2d<float, access::write> dstTex  [[ texture(1) ]],
    uint2                           gid     [[ thread_position_in_grid ]])
{
    uint W = srcTex.get_width();
    uint H = srcTex.get_height();
    if (gid.x >= W || gid.y >= H) return;

    // Gaussian weights normalised for σ=2.0, radius 4
    const float kW[5] = { 0.20417f, 0.18010f, 0.12378f, 0.06627f, 0.02763f };
    float4 col = srcTex.read(gid) * kW[0];
    for (int i = 1; i <= 4; ++i) {
        uint2 s0 = uint2(uint(clamp(int(gid.x)-i, 0, int(W)-1)), gid.y);
        uint2 s1 = uint2(uint(clamp(int(gid.x)+i, 0, int(W)-1)), gid.y);
        col += (srcTex.read(s0) + srcTex.read(s1)) * kW[i];
    }
    dstTex.write(col, gid);
}

/// bloomBlurV — vertical 9-tap Gaussian (σ=2.0). Ping-pongs back to bloomHalfTex1.
kernel void bloomBlurV(
    texture2d<float, access::read>  srcTex  [[ texture(0) ]],
    texture2d<float, access::write> dstTex  [[ texture(1) ]],
    uint2                           gid     [[ thread_position_in_grid ]])
{
    uint W = srcTex.get_width();
    uint H = srcTex.get_height();
    if (gid.x >= W || gid.y >= H) return;

    const float kW[5] = { 0.20417f, 0.18010f, 0.12378f, 0.06627f, 0.02763f };
    float4 col = srcTex.read(gid) * kW[0];
    for (int i = 1; i <= 4; ++i) {
        uint2 s0 = uint2(gid.x, uint(clamp(int(gid.y)-i, 0, int(H)-1)));
        uint2 s1 = uint2(gid.x, uint(clamp(int(gid.y)+i, 0, int(H)-1)));
        col += (srcTex.read(s0) + srcTex.read(s1)) * kW[i];
    }
    dstTex.write(col, gid);
}
"""#
