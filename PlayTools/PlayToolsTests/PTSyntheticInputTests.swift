import CoreGraphics
import Foundation
import Testing

@Suite
struct PTSyntheticInputTests {
    @Test
    func linearAgentCameraSwipe360RoundTripPreservesDisplacementWithinFivePercent() {
        var swipe = PTLinearAgentCameraSwipeState()
        let bounds = CGSize(width: 1280, height: 720)
        let anchor = CGPoint(x: 640, y: 360)

        var cumulativeDX: CGFloat = 0
        var lastPoint = anchor

        // Simulate 10 turns of 6 x 33.3ms slices turning right (+30 per slice) -> +1800 total.
        for _ in 0..<60 {
            let steps = swipe.step(anchor: anchor, boundsSize: bounds, deltaX: 30, deltaY: 0, scale: 1.0)
            #expect(!steps.isEmpty)
            // First slice emits BOTH .began and linear .moved without losing 1/6 displacement.
            for step in steps {
                switch step.phase {
                case .began:
                    lastPoint = step.point
                case .moved:
                    cumulativeDX += (step.point.x - lastPoint.x)
                    lastPoint = step.point
                case .ended:
                    break
                }
            }
        }

        // Now sweep left back -1800 total -> net displacement near 0 (< 5% of 1800 = 90).
        for _ in 0..<60 {
            let steps = swipe.step(anchor: anchor, boundsSize: bounds, deltaX: -30, deltaY: 0, scale: 1.0)
            for step in steps {
                switch step.phase {
                case .began:
                    lastPoint = step.point
                case .moved:
                    cumulativeDX += (step.point.x - lastPoint.x)
                    lastPoint = step.point
                case .ended:
                    break
                }
            }
        }

        let lifted = swipe.endSwipe()
        #expect(lifted != nil)
        #expect(!swipe.isActive)
        #expect(abs(cumulativeDX) < 90.0)
    }

    @Test
    func linearAgentCameraSwipeFirstSliceAndEdgeReanchorHaveZeroLossOrCooldown() {
        var swipe = PTLinearAgentCameraSwipeState()
        let bounds = CGSize(width: 200, height: 200)
        let anchor = CGPoint(x: 100, y: 100)

        // First slice immediately starts AND moves linearly by delta.
        let first = swipe.step(anchor: anchor, boundsSize: bounds, deltaX: 60, deltaY: 0, scale: 1.0)
        #expect(first.count == 2)
        #expect(first[0].phase == .began)
        #expect(first[0].point == anchor)
        #expect(first[1].phase == .moved)
        #expect(first[1].point.x == 160)

        // Next step crosses x > 200 -> immediate .ended, .began at center, .moved with zero cooldown!
        let wrap = swipe.step(anchor: anchor, boundsSize: bounds, deltaX: 50, deltaY: 0, scale: 1.0)
        #expect(wrap.count == 3)
        #expect(wrap[0].phase == .ended)
        #expect(wrap[1].phase == .began)
        #expect(wrap[1].point == anchor)
        #expect(wrap[2].phase == .moved)
        #expect(wrap[2].point.x == 150)
    }

    @Test
    func hidToVirtualKeyCodeMappingMatchesExpectedVirtualKeyNames() throws {
        let expected: [(hid: UInt16, name: String)] = [
            (26, "W"),
            (4, "A"),
            (22, "S"),
            (7, "D"),
            (8, "E"),
            (9, "F"),
            (20, "Q"),
            (44, "Spc"),
            (225, "Lshft"),
            (229, "Rshft"),
            (30, "1"),
            (31, "2"),
            (32, "3"),
            (33, "4"),
            (34, "5"),
            (41, "Esc"),
            (43, "Tab"),
            (57, "Caps"),
            (40, "Enter")
        ]

        for entry in expected {
            let virtualCode = try #require(
                KeyCodeNames.mapGCKeyCodeRawValueToNSEventVirtualCode[entry.hid],
                "Missing reverse mapping for HID \(entry.hid) (\(entry.name))"
            )
            #expect(KeyCodeNames.virtualCodes[virtualCode] == entry.name)
        }

        // Carbon virtual code 0 corresponds to 'A' and must not be filtered out as zero.
        #expect(KeyCodeNames.mapGCKeyCodeRawValueToNSEventVirtualCode[4] == 0)
        #expect(KeyCodeNames.mouseButtonName(for: 0) == KeyCodeNames.leftMouseButton)
        #expect(KeyCodeNames.mouseButtonName(for: 1) == KeyCodeNames.rightMouseButton)
        #expect(KeyCodeNames.mouseButtonName(for: 2) == KeyCodeNames.middleMouseButton)
        #expect(KeyCodeNames.mouseButtonName(for: -2) == "MBtn-2")
        #expect(KeyCodeNames.mouseButtonName(for: -3) == "MBtn-3")
    }

    @Test
    func linearAgentCameraSwipeVerticalPitchMatchesPhysicalMouseDirection() {
        var swipe = PTLinearAgentCameraSwipeState()
        let bounds = CGSize(width: 1280, height: 720)
        let anchor = CGPoint(x: 640, y: 360)

        let downSteps = swipe.step(anchor: anchor, boundsSize: bounds, deltaX: 0, deltaY: 25, scale: 1.0)
        #expect(downSteps.count == 2)
        #expect(downSteps[0].phase == .began)
        #expect(downSteps[1].phase == .moved)
        #expect(downSteps[1].point.x == anchor.x)
        #expect(downSteps[1].point.y == anchor.y + 25)

        let upSteps = swipe.step(anchor: anchor, boundsSize: bounds, deltaX: 0, deltaY: -10, scale: 1.0)
        #expect(upSteps.count == 1)
        #expect(upSteps[0].phase == .moved)
        #expect(upSteps[0].point.x == anchor.x)
        #expect(upSteps[0].point.y == anchor.y + 15)
    }
}
