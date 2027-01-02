import Foundation
import simd

public enum PageTurnDirection: Sendable, Equatable {
    case forward
    case backward
}

public struct PageCurlStyleConfig: Equatable, Sendable {
    /// Tightest allowed cone half-angle in radians (smaller = crisper thin-paper curl).
    public let minConeTheta: Double
    /// Maximum wrap angle in radians to prevent self-intersection near the closest corner.
    public let maxWrapAngle: Double
    /// Backside mirrored ink bleed-through opacity (0...1).
    public let bleedThroughOpacity: Double
    /// Cast shadow opacity on light themes (0...1).
    public let shadowStrengthLight: Double
    /// Cast shadow opacity on dark themes (0...1).
    public let shadowStrengthDark: Double
    /// Restrained matte edge highlight on dark themes (0...1, zero plastic specular stripe).
    public let darkEdgeHighlight: Double
    /// Duration of crisp simulated edge-tap / keyboard page turns in seconds.
    public let simulatedTurnDuration: Double

    public init(
        minConeTheta: Double = 0.24,
        maxWrapAngle: Double = 2.65,
        bleedThroughOpacity: Double = 0.15,
        shadowStrengthLight: Double = 0.30,
        shadowStrengthDark: Double = 0.42,
        darkEdgeHighlight: Double = 0.055,
        simulatedTurnDuration: Double = 0.34
    ) {
        self.minConeTheta = min(max(minConeTheta, 0.18), .pi * 0.49)
        self.maxWrapAngle = min(max(maxWrapAngle, 1.2), .pi * 0.94)
        self.bleedThroughOpacity = min(max(bleedThroughOpacity, 0), 1)
        self.shadowStrengthLight = min(max(shadowStrengthLight, 0), 1)
        self.shadowStrengthDark = min(max(shadowStrengthDark, 0), 1)
        self.darkEdgeHighlight = min(max(darkEdgeHighlight, 0), 0.2)
        self.simulatedTurnDuration = max(0.12, simulatedTurnDuration)
    }

    public static let crispThinPaper = PageCurlStyleConfig()
}

public struct PageCurlParameters: Equatable, Sendable {
    public let progress: Double
    public let coneTheta: Double
    public let coneApexY: Double
    public let coneRotation: Double
    public let coneBlend: Double
    public let shadowStrength: Double

    public var isFlat: Bool {
        progress <= 0.0001 || (coneBlend <= 0.0001 && abs(coneRotation) <= 0.0001)
    }

    public init(
        progress: Double,
        coneTheta: Double,
        coneApexY: Double,
        coneRotation: Double,
        coneBlend: Double,
        shadowStrength: Double
    ) {
        self.progress = progress
        self.coneTheta = coneTheta
        self.coneApexY = coneApexY
        self.coneRotation = coneRotation
        self.coneBlend = coneBlend
        self.shadowStrength = shadowStrength
    }

    public static let flat = PageCurlParameters(
        progress: 0,
        coneTheta: .pi * 0.5,
        coneApexY: 1.55,
        coneRotation: 0,
        coneBlend: 0,
        shadowStrength: 0
    )
}

public enum PageCurlSolver {
    /// Computes normalized drag progress in `[0, 1]` from grab/drag points in `[0, 1] x [0, 1]`.
    public static func progress(
        grabPoint: SIMD2<Double>,
        dragPoint: SIMD2<Double>,
        direction: PageTurnDirection
    ) -> Double {
        let clampedGrabX = clamp(grabPoint.x, 0.0, 1.0)
        let clampedDragX = clamp(dragPoint.x, 0.0, 1.0)
        let raw: Double
        switch direction {
        case .forward:
            let span = max(clampedGrabX, 0.35)
            raw = (clampedGrabX - clampedDragX) / span
        case .backward:
            let span = max(1.0 - clampedGrabX, 0.35)
            raw = (clampedDragX - clampedGrabX) / span
        }
        return clamp(raw, 0.0, 1.0)
    }

    /// Solves conical curl parameters from interactive pointer coordinates in normalized `[0, 1]` page space.
    public static func solveDrag(
        dragPoint: SIMD2<Double>,
        grabPoint: SIMD2<Double>,
        direction: PageTurnDirection,
        aspect: Double,
        config: PageCurlStyleConfig = .crispThinPaper
    ) -> PageCurlParameters {
        let safeAspect = safePositiveAspect(aspect)
        let safeGrab = SIMD2<Double>(clamp(grabPoint.x, 0.0, 1.0), clamp(grabPoint.y, 0.0, 1.0))
        let safeDrag = SIMD2<Double>(clamp(dragPoint.x, 0.0, 1.0), clamp(dragPoint.y, 0.0, 1.0))
        let p = progress(grabPoint: safeGrab, dragPoint: safeDrag, direction: direction)

        let effectiveY = clamp(safeGrab.y * 0.45 + safeDrag.y * 0.55, 0.0, 1.0)
        return solveForProgress(
            progress: p,
            focusY: effectiveY,
            direction: direction,
            aspect: safeAspect,
            config: config
        )
    }

    /// Solves conical curl parameters along a natural corner-pull arc for edge-tap and keyboard turns.
    public static func solveSimulated(
        progress: Double,
        cornerY: Double = 0.78,
        direction: PageTurnDirection,
        aspect: Double,
        config: PageCurlStyleConfig = .crispThinPaper
    ) -> PageCurlParameters {
        let safeAspect = safePositiveAspect(aspect)
        let p = clamp(progress, 0.0, 1.0)
        // Slight inward vertical arc as the virtual thumb peels the corner across the page.
        let focusY = clamp(cornerY - 0.14 * sin(p * .pi), 0.0, 1.0)
        return solveForProgress(
            progress: p,
            focusY: focusY,
            direction: direction,
            aspect: safeAspect,
            config: config
        )
    }

    private static func solveForProgress(
        progress: Double,
        focusY: Double,
        direction: PageTurnDirection,
        aspect: Double,
        config: PageCurlStyleConfig
    ) -> PageCurlParameters {
        let visualProgress = direction == .forward ? progress : (1.0 - progress)
        if visualProgress <= 0.0001 {
            return .flat
        }

        // Map vertical grab position to cone apex along the spine x = 0.
        // Pulling bottom-right (focusY > 0.5) puts apex below bottom edge (apexY > 1) so the bottom curls tightest.
        // Pulling top-right (focusY < 0.5) puts apex above top edge (apexY < 0) so the top curls tightest.
        // Pulling near the vertical midpoint pushes apex farther out for a gentler cylinder-like roll.
        let centered = focusY - 0.5 // [-0.5, 0.5]
        let apexY: Double
        if abs(centered) < 0.08 {
            apexY = centered >= 0 ? 3.2 : -2.2
        } else if centered > 0 {
            let t = clamp((centered - 0.08) / 0.42, 0.0, 1.0)
            apexY = 3.2 + (1.32 - 3.2) * t
        } else {
            let t = clamp((-centered - 0.08) / 0.42, 0.0, 1.0)
            apexY = -2.2 + (-0.32 - (-2.2)) * t
        }

        // Compute tightest non-self-intersecting cone angle for this apex and page aspect.
        let distTop = max(abs(0.0 - apexY), 1e-3)
        let distBottom = max(abs(1.0 - apexY), 1e-3)
        let betaMax = max(atan2(aspect, distTop), atan2(aspect, distBottom))
        let safeMinSinT = min(0.99, max(sin(config.minConeTheta), betaMax / config.maxWrapAngle))
        let tightTheta = asin(safeMinSinT)

        // Crisp curl envelope: tightens rapidly on lift, peaks around mid-turn, relaxes as page clears spine.
        let curlEnvelope = sin(pow(clamp(visualProgress, 0.0, 1.0), 0.72) * .pi)
        let coneTheta = (.pi * 0.5) + (tightTheta - .pi * 0.5) * curlEnvelope
        // Delay spine swing slightly so the curled backside scroll sweeps across the middle of the viewport.
        let coneRotation = pow(clamp(visualProgress, 0.0, 1.0), 1.45) * .pi
        let coneBlend = visualProgress <= 0.0001 ? 0.0 : clamp(visualProgress * 4.0, 0.0, 1.0)
        let shadowEnvelope = sin(clamp(visualProgress, 0.0, 1.0) * .pi)

        return PageCurlParameters(
            progress: visualProgress,
            coneTheta: coneTheta,
            coneApexY: apexY,
            coneRotation: coneRotation,
            coneBlend: coneBlend,
            shadowStrength: shadowEnvelope
        )
    }

    /// Exact developable cone mapping (Hong, Card, Chen 2006) matching `PageCurlShaders.metal`.
    /// Page spans `x in [0, aspect]` (spine pinned at `x = 0`) and `y in [0, 1]` (`y = 0` top).
    public static func deformPoint(
        uv: SIMD2<Double>,
        aspect: Double,
        params: PageCurlParameters
    ) -> SIMD3<Double> {
        let safeAspect = safePositiveAspect(aspect)
        let u = clamp(uv.x, 0.0, 1.0)
        let v = clamp(uv.y, 0.0, 1.0)
        let x = u * safeAspect
        let y = v

        if params.coneBlend <= 0.0001 {
            return SIMD3<Double>(x, y, 0.0)
        }

        let sgn = params.coneApexY <= 0.5 ? 1.0 : -1.0
        let dy = sgn * (y - params.coneApexY)
        let r = sqrt(x * x + dy * dy)
        let safeTheta = clamp(params.coneTheta, 0.18, .pi * 0.5)
        let sinT = sin(safeTheta)
        let cosT = cos(safeTheta)

        let beta = atan2(x, dy)
        let phi = beta / sinT

        let axis = SIMD3<Double>(0.0, sgn * cosT, sinT)
        let up = SIMD3<Double>(0.0, sgn * sinT, -cosT)
        let right = SIMD3<Double>(1.0, 0.0, 0.0)
        let apex = SIMD3<Double>(0.0, params.coneApexY, 0.0)

        let conePos = apex + (r * cosT) * axis + (r * sinT) * (cos(phi) * up + sin(phi) * right)
        let blended = SIMD3<Double>(x, y, 0.0) + (conePos - SIMD3<Double>(x, y, 0.0)) * clamp(params.coneBlend, 0.0, 1.0)

        let cr = cos(params.coneRotation)
        let sr = sin(params.coneRotation)
        return SIMD3<Double>(
            blended.x * cr - blended.z * sr,
            blended.y,
            blended.x * sr + blended.z * cr
        )
    }

    private static func safePositiveAspect(_ aspect: Double) -> Double {
        guard aspect.isFinite, aspect > 0.05 else { return 0.461 }
        return min(aspect, 4.0)
    }

    private static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        guard value.isFinite else { return lower }
        return min(max(value, lower), upper)
    }
}
