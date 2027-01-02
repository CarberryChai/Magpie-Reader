import Foundation
import simd

public enum PageCurlOutcome: Equatable, Sendable {
    case commit
    case cancel
}

public struct PageCurlSession: Equatable, Sendable {
    public let direction: PageTurnDirection
    /// Static flat page drawn underneath the turning page.
    public let basePage: ReaderPage
    /// Curled page deformed by the conical mesh (always the "right-side/current" page on forward, or incoming previous page on backward).
    public let turningPage: ReaderPage
    public let targetChapterIndex: Int
    public let targetPageIndex: Int
    public var grabPoint: SIMD2<Double>
    public var dragPoint: SIMD2<Double>
    public var progress: Double

    public init(
        direction: PageTurnDirection,
        basePage: ReaderPage,
        turningPage: ReaderPage,
        targetChapterIndex: Int,
        targetPageIndex: Int,
        grabPoint: SIMD2<Double>,
        dragPoint: SIMD2<Double>,
        progress: Double
    ) {
        self.direction = direction
        self.basePage = basePage
        self.turningPage = turningPage
        self.targetChapterIndex = targetChapterIndex
        self.targetPageIndex = targetPageIndex
        self.grabPoint = grabPoint
        self.dragPoint = dragPoint
        self.progress = progress
    }
}

public struct PageCurlSettlingSession: Equatable, Sendable {
    public var session: PageCurlSession
    public let outcome: PageCurlOutcome
    public var velocity: Double
    public var elapsed: Double
    public let duration: Double
    public let startProgress: Double
    public let isSimulatedTap: Bool

    public var targetProgress: Double {
        outcome == .commit ? 1.0 : 0.0
    }
}

public enum PageCurlPhase: Equatable, Sendable {
    case idle
    case dragging(PageCurlSession)
    case settling(PageCurlSettlingSession)
}

public enum PageCurlStepResult: Equatable, Sendable {
    case idle
    case active(PageCurlParameters, PageCurlSession)
    case finished(PageCurlOutcome, PageCurlSession)
}

/// Interruptible continuous state machine driving interactive drag curls,
/// velocity-projected spring completions, and crisp simulated corner turns.
public struct PageCurlStateMachine: Sendable {
    public private(set) var phase: PageCurlPhase = .idle

    /// Spring constants tuned for a crisp thin-paper release without rubbery bounce.
    private let springStiffness: Double = 260.0
    private let springDamping: Double = 28.0
    private let projectionHorizonSeconds: Double = 0.18
    private let commitThreshold: Double = 0.45

    public init() {}

    public var isActive: Bool {
        if case .idle = phase { return false }
        return true
    }

    public var activeSession: PageCurlSession? {
        switch phase {
        case .idle:
            return nil
        case .dragging(let session):
            return session
        case .settling(let settling):
            return settling.session
        }
    }

    public mutating func beginDrag(
        direction: PageTurnDirection,
        basePage: ReaderPage,
        turningPage: ReaderPage,
        targetChapterIndex: Int,
        targetPageIndex: Int,
        grabPoint: SIMD2<Double>
    ) {
        let clamped = clampPoint(grabPoint)
        let session = PageCurlSession(
            direction: direction,
            basePage: basePage,
            turningPage: turningPage,
            targetChapterIndex: targetChapterIndex,
            targetPageIndex: targetPageIndex,
            grabPoint: clamped,
            dragPoint: clamped,
            progress: 0.0
        )
        phase = .dragging(session)
    }

    public mutating func updateDrag(to point: SIMD2<Double>) {
        guard case .dragging(var session) = phase else { return }
        let clamped = clampPoint(point)
        session.dragPoint = clamped
        session.progress = PageCurlSolver.progress(
            grabPoint: session.grabPoint,
            dragPoint: clamped,
            direction: session.direction
        )
        phase = .dragging(session)
    }

    /// Ends an active drag using velocity projection to decide commit vs cancel,
    /// injecting the finger's normalized horizontal velocity into the settling spring.
    public mutating func endDrag(horizontalVelocityNormalized: Double) {
        guard case .dragging(let session) = phase else { return }
        let signedVelocity = session.direction == .forward
            ? -horizontalVelocityNormalized
            : horizontalVelocityNormalized
        let clampedVelocity = signedVelocity.isFinite ? min(max(signedVelocity, -6.0), 6.0) : 0.0
        let projected = session.progress + clampedVelocity * projectionHorizonSeconds
        let outcome: PageCurlOutcome = projected >= commitThreshold ? .commit : .cancel

        phase = .settling(
            PageCurlSettlingSession(
                session: session,
                outcome: outcome,
                velocity: clampedVelocity,
                elapsed: 0.0,
                duration: 0.34,
                startProgress: session.progress,
                isSimulatedTap: false
            )
        )
    }

    /// Recaptures an in-flight settling curl into interactive dragging at its current progress.
    /// Returns `true` if a settling curl was interrupted.
    @discardableResult
    public mutating func interruptSettlingWithDrag(at point: SIMD2<Double>) -> Bool {
        guard case .settling(let settling) = phase else { return false }
        var session = settling.session
        let clamped = clampPoint(point)
        let span = session.direction == .forward
            ? max(session.grabPoint.x, 0.35)
            : max(1.0 - session.grabPoint.x, 0.35)
        let offset = session.progress * span
        // Re-anchor grabPoint so the current curl progress stays continuous under the finger.
        let reanchoredX = session.direction == .forward
            ? min(max(clamped.x + offset, 0.35), 1.0)
            : min(max(clamped.x - offset, 0.0), 0.65)
        session.grabPoint = SIMD2<Double>(reanchoredX, clamped.y)
        session.dragPoint = clamped
        phase = .dragging(session)
        return true
    }

    /// Starts a crisp simulated corner-pull curl. If a previous settling turn is in flight,
    /// returns it immediately so the caller can commit/finalize it without dropping rapid inputs.
    @discardableResult
    public mutating func triggerSimulatedTurn(
        direction: PageTurnDirection,
        basePage: ReaderPage,
        turningPage: ReaderPage,
        targetChapterIndex: Int,
        targetPageIndex: Int,
        cornerY: Double = 0.78,
        duration: Double = PageCurlStyleConfig.crispThinPaper.simulatedTurnDuration
    ) -> (outcome: PageCurlOutcome, session: PageCurlSession)? {
        let displaced: (PageCurlOutcome, PageCurlSession)?
        switch phase {
        case .settling(let settling):
            displaced = (settling.outcome, settling.session)
        case .dragging(let existing):
            displaced = (.cancel, existing)
        case .idle:
            displaced = nil
        }

        let safeY = min(max(cornerY, 0.0), 1.0)
        let startX = direction == .forward ? 0.96 : 0.04
        let session = PageCurlSession(
            direction: direction,
            basePage: basePage,
            turningPage: turningPage,
            targetChapterIndex: targetChapterIndex,
            targetPageIndex: targetPageIndex,
            grabPoint: SIMD2<Double>(startX, safeY),
            dragPoint: SIMD2<Double>(startX, safeY),
            progress: 0.0
        )
        phase = .settling(
            PageCurlSettlingSession(
                session: session,
                outcome: .commit,
                velocity: 0.0,
                elapsed: 0.0,
                duration: max(0.12, duration),
                startProgress: 0.0,
                isSimulatedTap: true
            )
        )
        return displaced
    }

    public mutating func currentParameters(
        aspect: Double,
        config: PageCurlStyleConfig = .crispThinPaper
    ) -> PageCurlParameters {
        switch phase {
        case .idle:
            return .flat
        case .dragging(let session):
            return PageCurlSolver.solveDrag(
                dragPoint: session.dragPoint,
                grabPoint: session.grabPoint,
                direction: session.direction,
                aspect: aspect,
                config: config
            )
        case .settling(let settling):
            if settling.isSimulatedTap {
                return PageCurlSolver.solveSimulated(
                    progress: settling.session.progress,
                    cornerY: settling.session.grabPoint.y,
                    direction: settling.session.direction,
                    aspect: aspect,
                    config: config
                )
            }
            return PageCurlSolver.solveDrag(
                dragPoint: settling.session.dragPoint,
                grabPoint: settling.session.grabPoint,
                direction: settling.session.direction,
                aspect: aspect,
                config: config
            )
        }
    }

    /// Advances the state machine by `dt` seconds (clamped to protect against frame stalls).
    public mutating func step(
        dt: Double,
        aspect: Double,
        config: PageCurlStyleConfig = .crispThinPaper
    ) -> PageCurlStepResult {
        switch phase {
        case .idle:
            return .idle

        case .dragging(let session):
            let params = PageCurlSolver.solveDrag(
                dragPoint: session.dragPoint,
                grabPoint: session.grabPoint,
                direction: session.direction,
                aspect: aspect,
                config: config
            )
            return .active(params, session)

        case .settling(var settling):
            let safeDT = dt.isFinite ? min(max(dt, 0.0), 0.05) : (1.0 / 60.0)
            let target = settling.targetProgress

            if settling.isSimulatedTap {
                settling.elapsed += safeDT
                let normalized = min(max(settling.elapsed / max(settling.duration, 0.001), 0.0), 1.0)
                // Crisp cubic ease-out curve.
                let eased = 1.0 - pow(1.0 - normalized, 3.0)
                let newProgress = settling.startProgress + (target - settling.startProgress) * eased
                settling.session.progress = newProgress
                let span = settling.session.direction == .forward ? settling.session.grabPoint.x : (1.0 - settling.session.grabPoint.x)
                let dragX = settling.session.direction == .forward
                    ? settling.session.grabPoint.x - newProgress * span
                    : settling.session.grabPoint.x + newProgress * span
                settling.session.dragPoint = SIMD2<Double>(dragX, settling.session.grabPoint.y)

                if normalized >= 1.0 {
                    var completed = settling.session
                    completed.progress = target
                    phase = .idle
                    return .finished(settling.outcome, completed)
                }

                phase = .settling(settling)
                let params = PageCurlSolver.solveSimulated(
                    progress: newProgress,
                    cornerY: settling.session.grabPoint.y,
                    direction: settling.session.direction,
                    aspect: aspect,
                    config: config
                )
                return .active(params, settling.session)
            }

            // Semi-implicit Euler spring step for drag release with injected finger velocity.
            let substeps = 2
            let subDT = safeDT / Double(substeps)
            var x = settling.session.progress
            var v = settling.velocity
            for _ in 0..<substeps {
                let displacement = x - target
                let accel = -springStiffness * displacement - springDamping * v
                v += accel * subDT
                x += v * subDT
            }
            x = min(max(x, 0.0), 1.0)
            settling.elapsed += safeDT
            settling.velocity = v
            settling.session.progress = x

            let span = settling.session.direction == .forward
                ? max(settling.session.grabPoint.x, 0.35)
                : max(1.0 - settling.session.grabPoint.x, 0.35)
            let dragX = settling.session.direction == .forward
                ? settling.session.grabPoint.x - x * span
                : settling.session.grabPoint.x + x * span
            settling.session.dragPoint = SIMD2<Double>(
                min(max(dragX, 0.0), 1.0),
                settling.session.grabPoint.y
            )

            let settled = (abs(x - target) <= 0.002 && abs(v) <= 0.04) || settling.elapsed >= 0.9
            if settled {
                var completed = settling.session
                completed.progress = target
                phase = .idle
                return .finished(settling.outcome, completed)
            }

            phase = .settling(settling)
            let params = PageCurlSolver.solveDrag(
                dragPoint: settling.session.dragPoint,
                grabPoint: settling.session.grabPoint,
                direction: settling.session.direction,
                aspect: aspect,
                config: config
            )
            return .active(params, settling.session)
        }
    }

    public mutating func reset() {
        phase = .idle
    }

    private func clampPoint(_ point: SIMD2<Double>) -> SIMD2<Double> {
        let x = point.x.isFinite ? min(max(point.x, 0.0), 1.0) : 0.5
        let y = point.y.isFinite ? min(max(point.y, 0.0), 1.0) : 0.5
        return SIMD2<Double>(x, y)
    }
}
