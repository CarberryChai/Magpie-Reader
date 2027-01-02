import Foundation
import simd
import Testing
@testable import MagpieCore

struct PageCurlGeometryTests {
    @Test
    func spineStaysPinnedAndArcLengthConservedAcrossDragZones() {
        let aspect = 393.0 / 852.0
        let drags: [(String, SIMD2<Double>, SIMD2<Double>, PageTurnDirection)] = [
            ("top-right-forward", SIMD2(0.42, 0.16), SIMD2(0.95, 0.12), .forward),
            ("mid-right-forward", SIMD2(0.35, 0.50), SIMD2(0.95, 0.50), .forward),
            ("bottom-right-forward", SIMD2(0.40, 0.84), SIMD2(0.95, 0.88), .forward),
            ("extreme-clamped-forward", SIMD2(-5.0, 20.0), SIMD2(4.0, -3.0), .forward),
            ("mid-backward", SIMD2(0.55, 0.50), SIMD2(0.05, 0.72), .backward),
            ("bottom-backward", SIMD2(0.48, 0.86), SIMD2(0.04, 0.82), .backward),
        ]

        for (label, drag, grab, direction) in drags {
            let params = PageCurlSolver.solveDrag(
                dragPoint: drag,
                grabPoint: grab,
                direction: direction,
                aspect: aspect
            )
            #expect(params.coneTheta.isFinite, "\(label) coneTheta non-finite")
            #expect(params.coneApexY.isFinite, "\(label) coneApexY non-finite")
            #expect(params.coneRotation.isFinite, "\(label) coneRotation non-finite")

            // Spine edge u == 0 stays pinned on x = 0, z = 0 with original y.
            for i in 0...25 {
                let v = Double(i) / 25.0
                let p = PageCurlSolver.deformPoint(uv: SIMD2(0.0, v), aspect: aspect, params: params)
                let error = simd_length(p - SIMD3<Double>(0.0, v, 0.0))
                #expect(error < 1e-4, "\(label) spine drift \(error) at v=\(v)")
            }

            // Horizontal and vertical arc lengths remain isometric (developable surface).
            let samples = 40
            for row in 0...6 {
                let v = Double(row) / 6.0
                var prev = PageCurlSolver.deformPoint(uv: SIMD2(0.0, v), aspect: aspect, params: params)
                var arc = 0.0
                for col in 1...samples {
                    let u = Double(col) / Double(samples)
                    let cur = PageCurlSolver.deformPoint(uv: SIMD2(u, v), aspect: aspect, params: params)
                    #expect(cur.x.isFinite && cur.y.isFinite && cur.z.isFinite, "\(label) non-finite vertex")
                    arc += simd_length(cur - prev)
                    prev = cur
                }
                let relErr = abs(arc - aspect) / aspect
                #expect(relErr < 1e-3, "\(label) horizontal arc error \(relErr) at v=\(v)")
            }

            for col in 0...6 {
                let u = Double(col) / 6.0
                var prev = PageCurlSolver.deformPoint(uv: SIMD2(u, 0.0), aspect: aspect, params: params)
                var arc = 0.0
                for row in 1...samples {
                    let v = Double(row) / Double(samples)
                    let cur = PageCurlSolver.deformPoint(uv: SIMD2(u, v), aspect: aspect, params: params)
                    arc += simd_length(cur - prev)
                    prev = cur
                }
                let relErr = abs(arc - 1.0)
                #expect(relErr < 1e-3, "\(label) vertical arc error \(relErr) at u=\(u)")
            }
        }
    }

    @Test
    func zeroProgressProducesExactFlatPage() {
        let aspect = 0.461
        let params = PageCurlSolver.solveDrag(
            dragPoint: SIMD2(0.95, 0.8),
            grabPoint: SIMD2(0.95, 0.8),
            direction: .forward,
            aspect: aspect
        )
        #expect(params.isFlat)
        for u in [0.0, 0.25, 0.5, 0.75, 1.0] {
            for v in [0.0, 0.5, 1.0] {
                let p = PageCurlSolver.deformPoint(uv: SIMD2(u, v), aspect: aspect, params: params)
                #expect(simd_length(p - SIMD3<Double>(u * aspect, v, 0.0)) < 1e-12)
            }
        }
    }

    @Test
    func bottomRightDragCurlsBottomCornerAheadOfTopCorner() {
        let aspect = 393.0 / 852.0
        // At mid-drag, the grabbed corner sweeps farther left across the page than the opposite corner.
        let bottomMid = PageCurlSolver.solveDrag(
            dragPoint: SIMD2(0.55, 0.85),
            grabPoint: SIMD2(0.95, 0.85),
            direction: .forward,
            aspect: aspect
        )
        let topMid = PageCurlSolver.solveDrag(
            dragPoint: SIMD2(0.55, 0.15),
            grabPoint: SIMD2(0.95, 0.15),
            direction: .forward,
            aspect: aspect
        )

        let bBottomMid = PageCurlSolver.deformPoint(uv: SIMD2(1.0, 1.0), aspect: aspect, params: bottomMid)
        let bTopMid = PageCurlSolver.deformPoint(uv: SIMD2(1.0, 0.0), aspect: aspect, params: bottomMid)
        #expect(bBottomMid.x < bTopMid.x, "Bottom-right drag should pull bottom corner left ahead of top corner")

        let tBottomMid = PageCurlSolver.deformPoint(uv: SIMD2(1.0, 1.0), aspect: aspect, params: topMid)
        let tTopMid = PageCurlSolver.deformPoint(uv: SIMD2(1.0, 0.0), aspect: aspect, params: topMid)
        #expect(tTopMid.x < tBottomMid.x, "Top-right drag should pull top corner left ahead of bottom corner")

        // At early lift, the grabbed corner lifts higher in Z than the opposite corner.
        let bottomLift = PageCurlSolver.solveDrag(
            dragPoint: SIMD2(0.80, 0.85),
            grabPoint: SIMD2(0.95, 0.85),
            direction: .forward,
            aspect: aspect
        )
        let bBottomLift = PageCurlSolver.deformPoint(uv: SIMD2(1.0, 1.0), aspect: aspect, params: bottomLift)
        let bTopLift = PageCurlSolver.deformPoint(uv: SIMD2(1.0, 0.0), aspect: aspect, params: bottomLift)
        #expect(bBottomLift.z > bTopLift.z, "Bottom-right early lift should raise bottom corner higher in Z")

        let topLift = PageCurlSolver.solveDrag(
            dragPoint: SIMD2(0.80, 0.15),
            grabPoint: SIMD2(0.95, 0.15),
            direction: .forward,
            aspect: aspect
        )
        let tBottomLift = PageCurlSolver.deformPoint(uv: SIMD2(1.0, 1.0), aspect: aspect, params: topLift)
        let tTopLift = PageCurlSolver.deformPoint(uv: SIMD2(1.0, 0.0), aspect: aspect, params: topLift)
        #expect(tTopLift.z > tBottomLift.z, "Top-right early lift should raise top corner higher in Z")
    }

    @Test
    func nonFiniteInputsDoNotProduceNaN() {
        let params = PageCurlSolver.solveDrag(
            dragPoint: SIMD2(.nan, .infinity),
            grabPoint: SIMD2(-.infinity, .nan),
            direction: .forward,
            aspect: .nan
        )
        let p = PageCurlSolver.deformPoint(uv: SIMD2(.nan, 0.5), aspect: -1.0, params: params)
        #expect(p.x.isFinite && p.y.isFinite && p.z.isFinite)
    }
}
