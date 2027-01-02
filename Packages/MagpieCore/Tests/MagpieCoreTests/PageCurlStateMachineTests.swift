import Foundation
import simd
import Testing
@testable import MagpieCore

struct PageCurlStateMachineTests {
    private func makePage(chapter: Int, index: Int) -> ReaderPage {
        ReaderPage(
            chapterIndex: chapter,
            pageIndex: index,
            items: [
                .text(PageParagraphSlice(
                    chapterIndex: chapter,
                    paragraphIndex: index,
                    charRange: 0..<5,
                    text: "Hello",
                    isHeading: false,
                    isContinuation: false
                ))
            ]
        )
    }

    @Test
    func velocityProjectionCommitsShortFastFlickAndCancelsReverseFlick() {
        let p0 = makePage(chapter: 0, index: 0)
        let p1 = makePage(chapter: 0, index: 1)

        // Short forward drag (progress ~0.25) with fast leftward flick commits.
        var commitMachine = PageCurlStateMachine()
        commitMachine.beginDrag(
            direction: .forward,
            basePage: p1,
            turningPage: p0,
            targetChapterIndex: 0,
            targetPageIndex: 1,
            grabPoint: SIMD2(0.95, 0.7)
        )
        commitMachine.updateDrag(to: SIMD2(0.71, 0.7))
        commitMachine.endDrag(horizontalVelocityNormalized: -2.0)

        var outcome: PageCurlOutcome?
        for _ in 0..<120 {
            if case .finished(let result, _) = commitMachine.step(dt: 1.0 / 120.0, aspect: 0.46) {
                outcome = result
                break
            }
        }
        #expect(outcome == .commit)

        // Far forward drag (progress ~0.65) with fast rightward flick cancels back.
        var cancelMachine = PageCurlStateMachine()
        cancelMachine.beginDrag(
            direction: .forward,
            basePage: p1,
            turningPage: p0,
            targetChapterIndex: 0,
            targetPageIndex: 1,
            grabPoint: SIMD2(0.95, 0.7)
        )
        cancelMachine.updateDrag(to: SIMD2(0.33, 0.7))
        cancelMachine.endDrag(horizontalVelocityNormalized: 2.0)

        var cancelOutcome: PageCurlOutcome?
        for _ in 0..<120 {
            if case .finished(let result, _) = cancelMachine.step(dt: 1.0 / 120.0, aspect: 0.46) {
                cancelOutcome = result
                break
            }
        }
        #expect(cancelOutcome == .cancel)
    }

    @Test
    func interruptingSettlingCurlRecapturesDraggingContinuously() {
        let p0 = makePage(chapter: 0, index: 0)
        let p1 = makePage(chapter: 0, index: 1)
        var machine = PageCurlStateMachine()
        machine.beginDrag(
            direction: .forward,
            basePage: p1,
            turningPage: p0,
            targetChapterIndex: 0,
            targetPageIndex: 1,
            grabPoint: SIMD2(0.95, 0.7)
        )
        machine.updateDrag(to: SIMD2(0.45, 0.7))
        machine.endDrag(horizontalVelocityNormalized: 0.0)
        _ = machine.step(dt: 1.0 / 60.0, aspect: 0.46)

        let beforeInterrupt = machine.activeSession?.progress ?? -1
        let interrupted = machine.interruptSettlingWithDrag(at: SIMD2(0.50, 0.65))
        #expect(interrupted)
        if case .dragging(let session) = machine.phase {
            #expect(abs(session.progress - beforeInterrupt) < 1e-6)
        } else {
            Issue.record("Expected machine to return to dragging after interrupting settling")
        }
    }

    @Test
    func rapidSimulatedTurnsReturnDisplacedTurnAndConvergeCrisply() {
        let p0 = makePage(chapter: 0, index: 0)
        let p1 = makePage(chapter: 0, index: 1)
        let p2 = makePage(chapter: 0, index: 2)
        var machine = PageCurlStateMachine()

        let firstDisplaced = machine.triggerSimulatedTurn(
            direction: .forward,
            basePage: p1,
            turningPage: p0,
            targetChapterIndex: 0,
            targetPageIndex: 1,
            duration: 0.34
        )
        #expect(firstDisplaced == nil)

        _ = machine.step(dt: 0.10, aspect: 0.46)

        let secondDisplaced = machine.triggerSimulatedTurn(
            direction: .forward,
            basePage: p2,
            turningPage: p1,
            targetChapterIndex: 0,
            targetPageIndex: 2,
            duration: 0.34
        )
        #expect(secondDisplaced?.outcome == .commit)
        #expect(secondDisplaced?.session.targetPageIndex == 1)

        var elapsed = 0.0
        var finalOutcome: PageCurlOutcome?
        while elapsed < 0.6 {
            elapsed += 1.0 / 120.0
            if case .finished(let outcome, let session) = machine.step(dt: 1.0 / 120.0, aspect: 0.46) {
                finalOutcome = outcome
                #expect(session.targetPageIndex == 2)
                break
            }
        }
        #expect(finalOutcome == .commit)
        #expect(elapsed <= 0.38)
    }
}
