import MetalKit
import SwiftUI

/// The grainy orange light behind the screens before Review, and inside the drawn card.
/// It drifts slowly and stands still with Reduce Motion or while the window can't be seen.
struct CardGlow: View {
    enum Style: Equatable {
        /// Rises from the bottom edge up to `level`, a share of the height. Clear above it.
        case rising(level: Double)
        /// Fills the whole view.
        case filled
    }

    let style: Style
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let gpu = GlowGPU.shared {
            GlowLayer(gpu: gpu, style: style, isLight: colorScheme == .light, isStill: reduceMotion)
                .accessibilityHidden(true)
        } else {
            LinearGradient(colors: [.orange.opacity(style == .filled ? 0.7 : 0), .orange], startPoint: .center, endPoint: .bottom)
                .accessibilityHidden(true)
        }
    }
}

/// The compiled shader, shared by every glow.
@MainActor
private final class GlowGPU {
    static let shared = GlowGPU()

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let pipeline: any MTLRenderPipelineState
    /// One clock for all, so a glow that comes back continues where the others are.
    let start = CACurrentMediaTime()

    private init?() {
        // Compiled when the app runs: a `.metal` file would need Xcode's Metal toolchain,
        // an extra download, on every machine that builds Copier.
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: glowShader, options: nil)
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "glowVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "glowFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
    }
}

private struct GlowLayer: NSViewRepresentable {
    let gpu: GlowGPU
    let style: CardGlow.Style
    let isLight: Bool
    let isStill: Bool

    func makeNSView(context: Context) -> GlowView { GlowView(gpu: gpu) }

    func updateNSView(_ view: GlowView, context: Context) {
        view.show(style, isLight: isLight, isStill: isStill)
    }
}

private final class GlowView: MTKView, MTKViewDelegate {
    /// Matches `Uniforms` in the shader.
    private struct Uniforms {
        var size: SIMD2<Float> = .zero
        var time: Float = 0
        var level: Float = 0
        var isLight: Float = 0
        var isFilled: Float = 0
    }

    private let gpu: GlowGPU
    private var uniforms = Uniforms()
    private var targetLevel: Float?
    private var isStill = false
    private var occlusion: (any NSObjectProtocol)?
    private var displaySleep: [any NSObjectProtocol] = []

    init(gpu: GlowGPU) {
        self.gpu = gpu
        super.init(frame: .zero, device: gpu.device)
        colorPixelFormat = .bgra8Unorm
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        layer?.isOpaque = false
        preferredFramesPerSecond = 20
        delegate = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    override var isOpaque: Bool { false }

    /// Purely decorative: clicks go to what lies on top or behind.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ style: CardGlow.Style, isLight: Bool, isStill: Bool) {
        if case let .rising(level) = style {
            // The first level shows at once, later ones are eased towards.
            if targetLevel == nil || isStill { uniforms.level = Float(level) }
            targetLevel = Float(level)
        }
        uniforms.isFilled = style == .filled ? 1 : 0
        uniforms.isLight = isLight ? 1 : 0
        self.isStill = isStill
        updatePause()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = window.map { window in
            NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePause() }
            }
        }
        // A window counts as visible even while the display is off.
        let workspace = NSWorkspace.shared.notificationCenter
        displaySleep.forEach(workspace.removeObserver)
        displaySleep = window == nil ? [] : [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification].map { name in
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePause() }
            }
        }
        updatePause()
    }

    private func updatePause() {
        let isVisible = window?.occlusionState.contains(.visible) == true && CGDisplayIsAsleep(CGMainDisplayID()) == 0
        isPaused = isStill || !isVisible
        // Paused, it still draws when its size or colours change.
        enableSetNeedsDisplay = isPaused
        if isPaused { needsDisplay = true }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let buffer = gpu.queue.makeCommandBuffer(), let encoder = buffer.makeRenderCommandEncoder(descriptor: pass)
        else { return }
        uniforms.size = SIMD2(Float(drawableSize.width), Float(drawableSize.height))
        uniforms.time = isStill ? 0 : Float(CACurrentMediaTime() - gpu.start)
        if let targetLevel { uniforms.level += (targetLevel - uniforms.level) * 0.12 }
        encoder.setRenderPipelineState(gpu.pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }
}

private let glowShader = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms { float2 size; float time; float level; float isLight; float isFilled; };

vertex float4 glowVertex(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
}

static float random(float2 p) {
    float3 q = fract(float3(p.xyx) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

static float smoothNoise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3 - 2 * f);
    return mix(mix(random(i), random(i + float2(1, 0)), f.x),
               mix(random(i + float2(0, 1)), random(i + float2(1, 1)), f.x), f.y);
}

static float clouds(float2 p) {
    return 0.6 * smoothNoise(p) + 0.28 * smoothNoise(p * 2.03 + 7) + 0.12 * smoothNoise(p * 4.1 + 3);
}

/// Lays `color` over what is there, premultiplied.
static float4 over(float4 below, float3 color, float amount) {
    return below * (1 - amount) + float4(color, 1) * amount;
}

fragment float4 glowFragment(float4 position [[position]], constant Uniforms &u [[buffer(0)]]) {
    // Up is 1, like the levels.
    float2 at = float2(position.x / u.size.x, 1 - position.y / u.size.y);
    float2 p = at * float2(u.size.x / u.size.y, 1);
    float t = 20 * 0.045 + u.time * 0.045;
    float2 warp = float2(clouds(p * 1.3 + t), clouds(p * 1.3 + float2(5.2, 1.3) - t));
    float cloud = clouds(p * 1.15 + warp * 1.5 + float2(t * 0.6, -t * 0.4));
    bool filled = u.isFilled > 0.5;
    bool light = u.isLight > 0.5 && !filled;

    float heat;
    if (filled) {
        heat = 0.12 + cloud * 0.8 + 0.36 * (1 - at.y) + 0.15 * (at.x - 0.5);
    } else {
        float top = u.level + 0.4 * (warp.x - 0.5) + 0.1 * sin(p.x * 2.1 + t * 3);
        heat = 1.02 * pow(clamp(1 - at.y / top, 0.0, 1.0), 1.15)
            + (cloud - 0.5) * 0.42 * (1 - smoothstep(0.05, top, at.y));
    }

    // Moving the grain through the colour steps breaks up their edges.
    float grain = random(floor(position.xy) + 0.5) - 0.5;
    float strength = smoothstep(0.02, 0.3, heat);
    heat += grain * 0.2 * strength;

    float4 c = filled ? float4(0.32, 0.07, 0.06, 1) : float4(0);
    c = over(c, filled ? float3(0.55, 0.13, 0.08) : light ? float3(1, 0.8, 0.66) : float3(0.3, 0.075, 0.055), smoothstep(0.0, 0.34, heat));
    c = over(c, filled ? float3(0.93, 0.3, 0.05) : light ? float3(1, 0.56, 0.27) : float3(0.8, 0.215, 0.05), smoothstep(0.26, 0.58, heat));
    c = over(c, float3(1, 0.47, 0.1), smoothstep(0.5, 0.78, heat));
    c = over(c, float3(1, 0.77, 0.46), smoothstep(0.78, 1.08, heat));
    c.rgb = clamp(c.rgb + grain * 0.1 * strength, 0.0, c.a);
    return c;
}
"""
