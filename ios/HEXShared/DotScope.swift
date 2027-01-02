import Metal
import QuartzCore
import SwiftUI
import UIKit

// MARK: - Analytical Spring (`src/spring.rs`)

nonisolated struct DotSpringSpec: Equatable, Sendable {
    var duration: Float
    var bounce: Float

    static let reducedFade = DotSpringSpec(duration: 0.18, bounce: 0.0)

    var omega: Float {
        (2.0 * .pi) / max(duration, 0.01)
    }

    var zeta: Float {
        if bounce >= 0 {
            return max(1.0 - bounce, 0.0)
        }
        return 1.0 / max(1.0 + bounce, 0.01)
    }
}

nonisolated struct DotSpring: Equatable, Sendable {
    private static let criticalTolerance: Float = 1e-4

    var x: Float
    var v: Float = 0
    var target: Float

    init(at value: Float) {
        self.x = value
        self.v = 0
        self.target = value
    }

    mutating func jump(_ value: Float) {
        x = value
        v = 0
        target = value
    }

    mutating func step(to newTarget: Float, spec: DotSpringSpec, dt: Float) {
        target = newTarget
        guard dt > 0, dt.isFinite else { return }

        let omega = spec.omega
        let zeta = spec.zeta
        let x0 = x - target
        let v0 = v

        if zeta < 1.0 - Self.criticalTolerance {
            let decay = zeta * omega
            let omegaD = omega * sqrt(1.0 - zeta * zeta)
            let expTerm = exp(-decay * dt)
            let s = sin(omegaD * dt)
            let c = cos(omegaD * dt)
            let sinOverD = s / omegaD
            x = target + expTerm * (x0 * (c + decay * sinOverD) + v0 * sinOverD)
            v = expTerm * (-x0 * omega * omega * sinOverD + v0 * (c - decay * sinOverD))
        } else if zeta > 1.0 + Self.criticalTolerance {
            let root = sqrt(zeta * zeta - 1.0)
            let rootSum = zeta + root
            let slowRoot = -omega / rootSum
            let fastRoot = -omega * rootSum
            let denom = slowRoot - fastRoot
            let slowExp = exp(slowRoot * dt)
            let fastExp = exp(fastRoot * dt)
            let p00 = (-fastRoot * slowExp + slowRoot * fastExp) / denom
            let p01 = (slowExp - fastExp) / denom
            let p10 = slowRoot * fastRoot * (fastExp - slowExp) / denom
            let p11 = (slowRoot * slowExp - fastRoot * fastExp) / denom
            x = target + p00 * x0 + p01 * v0
            v = p10 * x0 + p11 * v0
        } else {
            let expTerm = exp(-omega * dt)
            let c = v0 + omega * x0
            x = target + (x0 + c * dt) * expTerm
            v = (v0 - omega * c * dt) * expTerm
        }
    }
}

// MARK: - Loudness

nonisolated enum DotScopeSimulation {
    private static let tau: Float = 2.0 * .pi

    static func demoLoudness(at time: Float) -> Float {
        let phraseDur: Float = 2.4
        let spokenDur: Float = 1.7
        let phrase = floor(time / phraseDur)
        let t = time - phrase * phraseDur
        let level: Float
        if t > spokenDur {
            level = 0.04
        } else {
            let shape = pow(max(0.0, sin(.pi * t / spokenDur)), 0.4)
            let rate = tau * (4.3 + 0.6 * sin(phrase * 1.7))
            let syllable = 0.5 + 0.5 * sin(rate * t + phrase)
            let stress = 0.75 + 0.25 * sin(tau * 1.1 * t + 2.0 * phrase)
            level = min(1.0, max(0.0, 0.08 + 0.82 * shape * pow(syllable, 1.6) * stress))
        }
        return -58.0 + 28.0 * level
    }

    static func loudness(fromNormalized level: Float) -> Float {
        let clamped = min(1.0, max(0.0, level))
        return clamped <= 0.001 ? -90.0 : (-54.0 + 34.0 * clamped)
    }
}

// MARK: - Metal GPU Pipeline (`DotSwipeCueView`)

enum DotScopePhase: Equatable, Sendable {
    case hidden
    case idle
    case starting
    case recording
    case processing
    case failed
}

/// Where the voice wave is drawn: in the app or in the keyboard's strip.
enum DotScopeLook: Equatable {
    case ios
    case strip
}

struct DotSwipeCueMetalUniforms {
    var metrics: SIMD4<Float>
    var grid: SIMD4<Float>
    var base: SIMD4<Float>
    var core: SIMD4<Float>
}

@MainActor
final class DotScopeMetalPipeline {
    static let shared: DotScopeMetalPipeline? = DotScopeMetalPipeline()

    let device: MTLDevice
    let queue: MTLCommandQueue

    private let vertexFunction: MTLFunction
    private let swipeFragmentFunction: MTLFunction?
    private var cachedSwipePipeline: MTLRenderPipelineState?
    private var didAttemptSwipePipeline = false

    /// Built on first use. Only the main app's home-indicator cue draws it, so
    /// the keyboard extension never compiles a second render pipeline.
    var swipePipeline: MTLRenderPipelineState? {
        if !didAttemptSwipePipeline {
            didAttemptSwipePipeline = true
            cachedSwipePipeline = makeSwipePipeline()
        }
        return cachedSwipePipeline
    }

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return nil
        }
        let bundle = Bundle(for: DotScopeMetalPipeline.self)
        guard let library = (try? device.makeDefaultLibrary(bundle: bundle)) ?? device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "dot_scope_vertex") else {
            return nil
        }

        self.device = device
        self.queue = queue
        self.vertexFunction = vertex
        self.swipeFragmentFunction = library.makeFunction(name: "dot_swipe_cue_fragment")
    }

    private func makeSwipePipeline() -> MTLRenderPipelineState? {
        guard let swipeFragmentFunction = self.swipeFragmentFunction else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.label = "Tell DotSwipeCue"
        desc.vertexFunction = vertexFunction
        desc.fragmentFunction = swipeFragmentFunction
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? device.makeRenderPipelineState(descriptor: desc)
    }
}

extension CAMetalLayer {
    /// Keeps the Metal Performance HUD (Settings › Developer › Graphics HUD) off Hex's dot
    /// layers. It draws inside a layer, at its top right: on the home well its frame-rate
    /// readout sat under the Dictate pill, which looked like a second label (TestFlight build
    /// 56, "UI bug"). A launch with `MTL_HUD_ENABLED=1`, as from Xcode, keeps it.
    func hidesDeveloperHUD() {
        guard ProcessInfo.processInfo.environment["MTL_HUD_ENABLED"] != "1" else { return }
        developerHUDProperties = ["mode": "disabled"]
    }
}

final class DisplayLinkProxy: NSObject {
    var tickHandler: ((CADisplayLink) -> Void)?

    @MainActor
    @objc func tick(_ link: CADisplayLink) {
        tickHandler?(link)
    }
}
