import AppKit
import SwiftUI
import XCTest
@testable import Codenotch

@MainActor
final class CursorGeometryTests: XCTestCase {
    private struct Screen: ScreenDescribing {
        var frameValue = CGRect(x: -1920, y: 100, width: 1920, height: 1080)
        var visibleFrameValue: CGRect { frameValue }
        var hardwareNotch: HardwareNotch?
        var displayIdentifier: String? { "same-display" }
    }

    private func model(edge: NotchEdge = .right, expanded: Bool = true) -> NotchViewModel {
        let model = NotchViewModel()
        model.edge = edge
        model.snapshots = (0..<3).map {
            ProviderSnapshot(id: "p\($0)", displayName: "Provider", glyph: .claude,
                             fidelity: .official, status: .ok, windows: [])
        }
        model.adopt(screen: Screen())
        model.isExpanded = expanded
        return model
    }

    private func geometry(_ model: NotchViewModel, size: CGSize? = nil) -> CursorGeometry {
        CursorGeometry(model: model,
                       placement: NotchPlacement(edge: model.edge, panelSize: size ?? model.panelSize))
    }

    // The previous uncached regions are the reference, including AppKit's
    // actual (rounded) panel size rather than the model's requested size.
    private func originalNotch(_ m: NotchViewModel, _ p: NotchPlacement) -> CGRect {
        p.rect(along: m.wings.first?.lead ?? m.slack, across: 0,
               length: m.drawnAlongExtent, depth: m.notchDepth * m.sizeScale)
    }

    private func originalPill(_ m: NotchViewModel, _ p: NotchPlacement) -> CGRect {
        // Joined, the hole and whatever is drawn either side of it — folded,
        // nothing is, and the hole is the whole target.
        if m.mergesWithCutout, let cutout = m.cutout {
            let middle = (m.cutoutSpan(cellCount: m.snapshots.count) + 2 * m.slack) / 2
            var lead = middle - cutout.width / 2, end = middle + cutout.width / 2
            for wing in m.wings where wing.length > 0 {
                lead = min(lead, wing.lead)
                end = max(end, wing.lead + wing.length)
            }
            return p.rect(along: lead, across: 0, length: end - lead, depth: m.wakeDepth)
        }
        let lead = m.restingAlongLead + (m.restingLength * m.sizeScale - m.wakeLength) / 2
        return p.rect(along: lead, across: 0, length: m.wakeLength, depth: m.wakeDepth)
    }

    private func originalHandle(_ m: NotchViewModel, _ p: NotchPlacement, grip: Bool) -> CGRect {
        let side = m.orbHotZone
        let points = m.orbHandlePoints + (grip ? [m.gripPoint] : [])
        let boxes = points.map { point -> CGRect in
            let centre = p.point(along: m.handleWing.lead + point.x * m.sizeScale,
                                 across: point.y * m.sizeScale)
            return CGRect(x: centre.x - side / 2, y: centre.y - side / 2,
                          width: side, height: side)
        }
        return boxes.dropFirst().reduce(boxes.first ?? .zero) { $0.union($1) }
    }

    func testRegionsMatchOnEveryEdgeFoldScaleAndCutoutState() {
        for edge in NotchEdge.allCases {
            for expanded in [false, true] {
                for scale in [CGFloat(0.6), 1.4] {
                    for cutout in [nil,
                                   CutoutProximity(depth: 38, overlap: 12, width: 220),
                                   CutoutProximity(depth: 38, overlap: 20, atTrailingEnd: true, width: 220),
                                   CutoutProximity(depth: 38, overlap: -5, width: 220, joined: false)] as [CutoutProximity?] {
                        let m = model(edge: edge, expanded: expanded)
                        m.requestedScale = scale
                        m.cutout = edge == .top ? cutout : nil
                        let requested = m.panelSize
                        let size = CGSize(width: requested.width.rounded(.up) + 1,
                                          height: requested.height.rounded(.up) + 1)
                        let g = geometry(m, size: size)
                        XCTAssertEqual(g.notchRect, originalNotch(m, g.placement))
                        XCTAssertEqual(g.pillRect, originalPill(m, g.placement))
                        for grip in [false, true] {
                            let handle = originalHandle(m, g.placement, grip: grip)
                            XCTAssertEqual(g.handleRect(gripRevealed: grip), handle)
                            XCTAssertEqual(g.liveRect(gripRevealed: grip), expanded
                                           ? originalNotch(m, g.placement).union(handle)
                                           : originalPill(m, g.placement))
                        }
                    }
                }
            }
        }
    }

    func testCellsAndRoundHandlesMatchTheModelOnEveryEdge() {
        for edge in NotchEdge.allCases {
            let m = model(edge: edge)
            m.requestedScale = 0.7
            if edge == .top {
                m.cutout = CutoutProximity(depth: 38, overlap: 20, atTrailingEnd: true, width: 220)
            }
            let g = geometry(m)
            for index in m.snapshots.indices {
                let along = m.ringAlong(index: index, in: m.cellWing)
                XCTAssertEqual(g.cellIndex(along: along), index)
            }
            XCTAssertNil(g.cellIndex(along: m.cellWing.lead - 100))
            for point in m.orbHandlePoints {
                let local = g.placement.point(along: m.handleWing.lead + point.x * m.sizeScale,
                                              across: point.y * m.sizeScale)
                XCTAssertTrue(g.isOverHandle(local))
            }
            let grip = g.placement.point(along: m.handleWing.lead + m.gripPoint.x * m.sizeScale,
                                         across: m.gripPoint.y * m.sizeScale)
            XCTAssertTrue(g.isOverGrip(grip))
            let outside = g.placement.point(along: m.handleWing.lead - 1000, across: 1000)
            XCTAssertFalse(g.isOverHandle(outside))
            XCTAssertFalse(g.isOverGrip(outside))
        }
    }

    func testRenderedSecondCellWinsWhenTheLayoutAndHitBandsDisagree() {
        let m = model(edge: .top)
        let g = geometry(m)
        let first = g.placement.point(along: m.ringAlong(index: 0, in: m.cellWing), across: 12)
        XCTAssertEqual(g.cellIndex(at: first), 0)
        m.renderedCellFrames[m.snapshots[1].id] =
            CGRect(x: first.x - 5, y: first.y - 5, width: 10, height: 10)
        XCTAssertEqual(g.cellIndex(at: first), 1)
        XCTAssertNil(g.cellIndex(at: CGPoint(x: -1000, y: -1000)))
        XCTAssertEqual(g.cellIndex(at: first), 1)
    }

    func testGripCanBeRevealedAndHiddenWithinTheSameEvaluation() {
        let m = model()
        let g = geometry(m)
        let withoutGrip = g.liveRect(gripRevealed: false)
        let withGrip = g.liveRect(gripRevealed: true)
        XCTAssertNotEqual(withoutGrip, withGrip)
        XCTAssertEqual(g.liveRect(gripRevealed: false), withoutGrip)
        XCTAssertEqual(withGrip, originalNotch(m, g.placement)
                       .union(originalHandle(m, g.placement, grip: true)))
    }

    func testNextEvaluationSeesContentTimeScaleAndSameIdentityScreenChanges() throws {
        let m = model()
        let first = geometry(m)
        let original = try XCTUnwrap(first.tooltipRect(index: 0))
        let originalNotch = first.notchRect
        m.snapshots[0].status = .error("More detail that changes the tooltip height")
        m.sessions["p0"] = (0..<4).map {
            AgentSession(id: "s\($0)", name: "Session", detail: "Task", state: .busy,
                         waitingFor: nil, since: m.now)
        }
        m.now = m.now.addingTimeInterval(60)
        m.requestedScale = 1.3
        m.adopt(screen: Screen(frameValue: CGRect(x: 0, y: -200, width: 2560, height: 1440)))
        let next = geometry(m)
        XCTAssertNotEqual(next.notchRect, originalNotch)
        XCTAssertNotEqual(try XCTUnwrap(next.tooltipRect(index: 0)), original)
        XCTAssertEqual(next.cellWing, m.cellWing)
        XCTAssertEqual(next.notchRect, self.originalNotch(m, next.placement))
        XCTAssertNil(next.tooltipRect(index: -1))
        XCTAssertNil(next.tooltipRect(index: m.snapshots.count))
        m.edge = .top
        m.adopt(screen: Screen(hardwareNotch: HardwareNotch(width: 230, height: 40)))
        m.isExpanded = false
        let folded = geometry(m)
        XCTAssertEqual(folded.liveRect(gripRevealed: false), originalPill(m, folded.placement))
    }

    func testTooltipKeepsItsCardAndGapOnEveryEdge() throws {
        for edge in NotchEdge.allCases {
            let m = model(edge: edge)
            m.visibleAlongRange = 200...800
            let g = geometry(m)
            let height = NotchLayout.cardHeight(windowCount: 0, sessionCap: m.sessionCap)
            let along = edge.isVertical ? height : NotchLayout.cardWidth
            let across = edge.isVertical ? NotchLayout.cardWidth : height
            let centre = m.tooltipAlong(index: 0, length: along)
            let expected = g.placement.rect(along: centre - along / 2, across: m.notchDrawnDepth,
                                            length: along,
                                            depth: NotchLayout.tailGap + NotchLayout.tailLength + across)
            XCTAssertEqual(try XCTUnwrap(g.tooltipRect(index: 0)), expected)
            XCTAssertEqual(g.tooltipRect(index: 0), expected)
        }
    }

    func testHoverExtensionChangesTheNotchSilhouetteItself() {
        let bounds = CGRect(x: 0, y: 0, width: 50, height: 240)
        var shape = SideNotchShape(edge: .right)
        shape.hoverCentre = 120
        shape.hoverSpan = 74
        shape.hoverFullSpan = 74
        XCTAssertFalse(shape.path(in: bounds).contains(CGPoint(x: -60, y: 120)))

        shape.hoverDepth = 170
        let extended = shape.path(in: bounds)
        XCTAssertTrue(extended.contains(CGPoint(x: -60, y: 120)))
        XCTAssertFalse(extended.contains(CGPoint(x: -60, y: 61)))
        XCTAssertTrue(extended.contains(CGPoint(x: 25, y: 79)))

        shape.hoverCentre = 150
        let moved = shape.path(in: bounds)
        XCTAssertTrue(moved.contains(CGPoint(x: -100, y: 150)))
        XCTAssertFalse(moved.contains(CGPoint(x: -100, y: 90)))
    }

    func testHoverContourCoversTextNearBothNotchEnds() {
        let bounds = CGRect(x: 0, y: 0, width: 50, height: 310)
        for centre in [CGFloat(74), CGFloat(155), CGFloat(236)] {
            var shape = SideNotchShape(edge: .right)
            shape.hoverCentre = centre
            shape.hoverSpan = CompactAIHoverCard.size.height
            shape.hoverFullSpan = CompactAIHoverCard.size.height
            shape.hoverDepth = 170
            let outline = shape.path(in: bounds)
            for y in [centre - 27, centre + 27] {
                XCTAssertTrue(outline.contains(CGPoint(x: -85, y: y)),
                              "The notch must cover the label at \(centre), \(y)")
            }
        }
    }

    func testCompactDollarAllowanceAndWidth() throws {
        let spend = CompactSpendBreakdown(usd: 1_200, pricedTokens: 100, totalTokens: 100)
        XCTAssertEqual(try XCTUnwrap(CompactAllowanceEstimate.calculate(spend: spend, fraction: 0.4, history: [], now: 0).remainingUSD),
                       1_800, accuracy: 0.01)
        XCTAssertNil(CompactAllowanceEstimate.calculate(spend: .init(), fraction: 0, history: [], now: 0).remainingUSD)
        XCTAssertEqual(CompactAllowanceEstimate.calculate(spend: spend, fraction: 1, history: [], now: 0).remainingUSD, 0)
        let snapshot = ProviderSnapshot(id: "fixture", displayName: "Large balance", glyph: .openai,
                                        fidelity: .official, status: .ok, windows: [
            LimitWindow(id: "weekly", label: "Weekly limit", usedFraction: 0.4,
                        money: UsageMoneyBreakdown(currency: "USD", spent: 18_789, remaining: 27_034))
        ])
        XCTAssertGreaterThan(CompactAIHoverCard.size(for: snapshot, edge: .right).width,
                             CompactAIHoverCard.size.width)
    }

    func testCompactHoverRendersFullHeightLabelsInsideTheContour() throws {
        let m = model()
        m.compactAIHover = true
        m.surfaceStyle = .solid
        m.snapshots = ["Account One", "Account Two", "Account Three"].map { name in
            ProviderSnapshot(id: "fixture-\(name)", displayName: name, glyph: .openai,
                             fidelity: .official, status: .ok, windows: [
                                LimitWindow(id: "weekly", label: "Weekly limit", usedFraction: 0.39,
                                            money: UsageMoneyBreakdown(currency: "USD", spent: 1_234, remaining: 2_345))
                             ])
        }
        let size = m.panelSize
        let scale: CGFloat = 2
        let directory = URL(fileURLWithPath: "/tmp/codenotch-label-preview", isDirectory: true)
        for index in m.snapshots.indices {
            m.hoveredIndex = index
            let g = geometry(m, size: size)
            let card = try XCTUnwrap(g.compactHoverRect(index: index))
            let renderer = ImageRenderer(content: NotchRootView(model: m)
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .dark))
            renderer.scale = scale
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let expectedRenderer = ImageRenderer(content: CompactAIHoverCard(
                snapshot: m.snapshots[index], edge: .right, drawsBackground: false)
                .environment(\.colorScheme, .dark))
            expectedRenderer.scale = scale
            let expected = NSBitmapImageRep(cgImage: try XCTUnwrap(expectedRenderer.cgImage))

            func brightPixels(_ bitmap: NSBitmapImageRep, in rect: CGRect) -> Int {
                let x0 = max(0, Int(rect.minX.rounded(.down)))
                let y0 = max(0, Int(rect.minY.rounded(.down)))
                let x1 = min(bitmap.pixelsWide, Int(rect.maxX.rounded(.up)))
                let y1 = min(bitmap.pixelsHigh, Int(rect.maxY.rounded(.up)))
                var count = 0
                guard x0 < x1, y0 < y1 else { return 0 }
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        if let c = bitmap.colorAt(x: x, y: y),
                           let rgb = c.usingColorSpace(.deviceRGB),
                           rgb.alphaComponent > 0.7,
                           rgb.redComponent + rgb.greenComponent + rgb.blueComponent > 2.0 {
                            count += 1
                        }
                    }
                }
                return count
            }
            let textRegion = CGRect(x: 0, y: 0, width: card.width - 12, height: card.height)
            let expectedCount = brightPixels(expected, in: textRegion.applying(CGAffineTransform(scaleX: scale, y: scale)))
            let drawnRegion = textRegion.offsetBy(dx: card.minX, dy: card.minY)
                .applying(CGAffineTransform(scaleX: scale, y: scale))
            let drawnCount = brightPixels(image, in: drawnRegion)
            XCTAssertGreaterThan(expectedCount, 100)
            XCTAssertGreaterThanOrEqual(Double(drawnCount), Double(expectedCount) * 0.95,
                                        "The complete label should be visible on ring \(index)")
            if FileManager.default.fileExists(atPath: directory.path) {
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent("ring-\(index).png"))
            }
        }
    }

    func testHoverContourStartsAsABulgeAndKeepsItsShapeBetweenRings() {
        let bounds = CGRect(x: 0, y: 0, width: 50, height: 300)
        var shape = SideNotchShape(edge: .right)
        shape.hoverCentre = 150
        shape.hoverFullSpan = 74
        shape.hoverSpan = 18
        shape.hoverDepth = 58
        let shallow = shape.path(in: bounds)
        let thickness = (90...210).filter { shallow.contains(CGPoint(x: -12, y: CGFloat($0))) }.count
        XCTAssertGreaterThan(thickness, 24, "thickness should lead the growing extension")

        shape.hoverSpan = 74
        shape.hoverDepth = 170
        let stationary = shape.path(in: bounds)
        let stationarySpan = (75...225).filter { stationary.contains(CGPoint(x: -60, y: CGFloat($0))) }.count
        shape.hoverTravelOrigin = 100
        shape.hoverTravelTarget = 200
        let travelling = shape.path(in: bounds)
        let travellingSpan = (75...225).filter { travelling.contains(CGPoint(x: -60, y: CGFloat($0))) }.count
        XCTAssertEqual(travellingSpan, stationarySpan, "travel should keep the lobe thickness steady")
    }

    func testCompactLobeWidthInterpolatesWithoutOvershootingBetweenProviders() {
        let bounds = CGRect(x: 0, y: 0, width: 60, height: 330)
        let centres: [CGFloat] = [75, 165, 255]
        let widths: [CGFloat] = [164, 211, 258]
        for source in centres.indices {
            for destination in centres.indices where source != destination {
                var start = SideNotchShape(edge: .right)
                start.hoverSpan = 98
                start.hoverFullSpan = 98
                start.hoverCentre = centres[source]
                start.hoverDepth = widths[source]
                var end = start
                end.hoverCentre = centres[destination]
                end.hoverDepth = widths[destination]
                end.hoverTravelOrigin = centres[source]
                end.hoverTravelTarget = centres[destination]
                let initial = start.animatableData
                let delta = end.animatableData - initial
                let growing = widths[destination] > widths[source]
                var lastWidth = widths[source]
                for step in 0...60 {
                    var sample = end
                    var offset = delta
                    offset.scale(by: Double(step) / 60)
                    sample.animatableData = initial + offset
                    let width = -sample.path(in: bounds).boundingRect.minX
                    XCTAssertEqual(width, sample.hoverDepth, accuracy: 0.8)
                    XCTAssertTrue(growing ? width >= lastWidth - 0.8 : width <= lastWidth + 0.8,
                                  "Width should change monotonically on every frame")
                    lastWidth = width
                }
                XCTAssertEqual(lastWidth, widths[destination], accuracy: 0.8)
            }
        }
    }

    func testCompactHoverCardAttachesToTheActiveRingOnEveryEdge() throws {
        for edge in NotchEdge.allCases {
            let m = model(edge: edge)
            let g = geometry(m)
            XCTAssertNil(g.compactHoverRect(index: 0))
            m.compactAIHover = true

            let first = try XCTUnwrap(g.compactHoverRect(index: 0))
            let second = try XCTUnwrap(g.compactHoverRect(index: 1))
            XCTAssertEqual(first.size, CompactAIHoverCard.size)
            XCTAssertEqual(g.tooltipRect(index: 0), first)
            XCTAssertTrue(first.intersects(g.notchRect))
            XCTAssertNotEqual(g.placement.along(of: CGPoint(x: first.midX, y: first.midY)),
                              g.placement.along(of: CGPoint(x: second.midX, y: second.midY)))
        }
    }

    func testEndLobesAlignWithTheOuterBodyEdges() throws {
        let m = model()
        m.compactAIHover = true
        let g = geometry(m)
        let top = try XCTUnwrap(g.compactHoverRect(index: 0))
        let bottom = try XCTUnwrap(g.compactHoverRect(index: m.snapshots.count - 1))
        XCTAssertEqual(top.minY, m.cellWing.lead + m.leadAllowance * m.sizeScale, accuracy: 0.01)
        XCTAssertEqual(bottom.maxY, m.cellWing.lead + m.cellWing.length - m.endAllowance * m.sizeScale, accuracy: 0.01)
    }

    func testClickTogglesDetailedCardAndAllowsItsInteraction() throws {
        let (controller, _) = try foldedController()
        defer { controller.stop() }
        controller.apply(.edgeHover)
        controller.model.compactAIHover = true
        controller.model.isExpanded = true
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let m = controller.model
        let initial = geometry(m, size: frame.size)
        let ring = initial.placement.point(along: m.ringAlong(index: 0, in: m.cellWing),
                                           across: m.notchDrawnDepth / 2)
        let click = CGPoint(x: ring.x, y: frame.height - ring.y)
        let panel = try XCTUnwrap(controller.panelContentViewForTesting?.window as? NotchPanel)
        func press(clickCount: Int) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: click, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                clickCount: clickCount, pressure: 1))
            panel.sendEvent(event)
        }
        controller.cursorMoved(at: ring)
        XCTAssertEqual(m.hoveredIndex, 0)
        XCTAssertNotNil(initial.compactHoverRect(index: 0))

        try press(clickCount: 1)
        XCTAssertTrue(m.showsDetailedHover(at: 0))
        let detailedGeometry = geometry(m, size: frame.size)
        XCTAssertNil(detailedGeometry.compactHoverRect(index: 0))
        let details = try XCTUnwrap(detailedGeometry.tooltipRect(index: 0))
        controller.cursorMoved(at: CGPoint(x: details.midX, y: details.midY))
        XCTAssertFalse(controller.foldScheduledForTesting)
        XCTAssertEqual(m.hoveredIndex, 0)

        controller.cursorMoved(at: ring)
        try press(clickCount: 2)
        XCTAssertFalse(m.showsDetailedHover(at: 0))
        XCTAssertNotNil(geometry(m, size: frame.size).compactHoverRect(index: 0))
    }

    func testOpeningRefreshesGeometryAfterSynchronousOnLook() throws {
        let controller = NotchWindowController()
        controller.show()
        defer { controller.stop() }
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let before = geometry(controller.model, size: frame.size)
        let wake = before.restingRect
        var looks = 0
        controller.onLook = {
            looks += 1
            controller.model.requestedScale = 1.4
            controller.model.snapshots = self.model().snapshots
            controller.relocate()
        }
        controller.cursorMoved(at: CGPoint(x: wake.midX, y: wake.midY))
        XCTAssertTrue(controller.model.isExpanded)
        XCTAssertGreaterThan(looks, 0)
        try assertPublishedLiveRectIsCurrent(controller)
    }

    func testHoverRefreshesGeometryAfterSynchronousOnLook() throws {
        let controller = NotchWindowController()
        controller.model.snapshots = model().snapshots
        controller.model.isExpanded = true
        controller.foldsForFullScreen = false
        controller.show()
        defer { controller.stop() }
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let m = controller.model
        let p = NotchPlacement(edge: m.edge, panelSize: frame.size)
        let local = p.point(along: m.ringAlong(index: 0, in: m.cellWing),
                            across: m.notchDepth * m.sizeScale / 2)
        var looks = 0
        controller.onLook = {
            looks += 1
            m.requestedScale = 0.6
            controller.relocate()
        }
        controller.cursorMoved(at: local)
        XCTAssertEqual(looks, 1)
        XCTAssertEqual(m.hoveredIndex, 0)
        try assertPublishedLiveRectIsCurrent(controller)
    }

    // The band around the folded pill reaches past it into other windows, so
    // passing through it on the way to a button there must not open the notch
    // on top of that button. Resting in it still does.
    private func foldedController() throws -> (NotchWindowController, CursorGeometry) {
        let controller = NotchWindowController()
        controller.model.snapshots = model().snapshots
        controller.foldsForFullScreen = false
        controller.mouseButtonHeld = { false }
        controller.screenshotIsActive = { false }
        controller.show()
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        XCTAssertFalse(controller.model.isExpanded)
        return (controller, geometry(controller.model, size: frame.size))
    }

    private func bandPoint(_ g: CursorGeometry, _ m: NotchViewModel) -> CGPoint {
        // On the pill's middle, halfway between its far side and the far side
        // of the wake region: in the band, off the pill.
        let along = g.placement.along(of: CGPoint(x: g.restingRect.midX, y: g.restingRect.midY))
        let pillDepth = m.restingDepth * m.sizeScale + m.edgeGap
        return g.placement.point(along: along, across: (pillDepth + m.wakeDepth) / 2)
    }

    func testEdgeHoverRevealsImmediatelyAcrossTheWiderStrip() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        controller.apply(.edgeHover)
        controller.apply(sessionActive: true)
        controller.peek(for: 5, focusing: nil)
        XCTAssertTrue(controller.model.isConcealed)

        controller.mouseButtonHeld = { false }
        let center = CGPoint(x: g.restingRect.midX, y: g.restingRect.midY)
        let along = g.placement.along(of: center)
        controller.cursorMoved(at: g.placement.point(along: along, across: 19))
        XCTAssertFalse(controller.model.isExpanded)

        let edge = g.placement.point(along: along, across: 17)
        controller.cursorMoved(at: edge)
        XCTAssertTrue(controller.model.isExpanded)
        XCTAssertFalse(controller.model.isConcealed)

        controller.foldForFullScreen()
        XCTAssertTrue(controller.model.isConcealed)
        if !controller.model.mergesWithCutout {
            XCTAssertEqual(controller.model.notchDepth, 0)
        }
        controller.apply(.onHover)
        XCTAssertFalse(controller.model.isConcealed)
        XCTAssertGreaterThan(controller.model.notchDepth, 0)
    }

    func testQuickSettingsKeepsTheNotchOpenAndUsesTheExistingSettingsAction() throws {
        let (controller, _) = try foldedController()
        defer { controller.stop() }
        let suite = "quick-settings-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        controller.model.quickSettingsPreferences = Preferences(defaults: defaults)
        controller.model.surfaceStyle = .solid
        controller.model.onCloseQuickSettings = { [weak controller] in controller?.closeQuickSettings() }
        controller.apply(.edgeHover)
        controller.model.isExpanded = true
        controller.model.hoveredIndex = 0
        controller.toggleQuickSettings()
        XCTAssertTrue(controller.model.quickSettingsOpen)
        XCTAssertNil(controller.model.hoveredIndex)
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let g = geometry(controller.model, size: frame.size)
        XCTAssertTrue(CGRect(origin: .zero, size: frame.size).contains(g.quickSettingsRect))
        controller.cursorMoved(at: CGPoint(x: -100, y: -100))
        XCTAssertTrue(controller.model.quickSettingsOpen)
        XCTAssertTrue(controller.model.isExpanded)
        XCTAssertFalse(controller.foldScheduledForTesting)

        let renderer = ImageRenderer(content: NotchRootView(model: controller.model)
            .frame(width: frame.width, height: frame.height)
            .environment(\.colorScheme, .dark))
        renderer.scale = 2
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        if FileManager.default.fileExists(atPath: "/tmp/codenotch-label-preview") {
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/codenotch-label-preview/quick-settings.png"))
        }
        let cashAccounts = ["Account One", "Account Two", "Account Three"].map { name in
            ProviderSnapshot(id: "fixture-\(name)", displayName: name, glyph: .openai,
                             fidelity: .official, status: .ok, windows: [
                LimitWindow(id: "weekly", label: "Weekly", usedFraction: 0.4,
                            money: UsageMoneyBreakdown(currency: "USD", spent: 1234, remaining: 2345))
            ])
        }
        let costsRenderer = ImageRenderer(content: QuickSettingsCard(
            preferences: try XCTUnwrap(controller.model.quickSettingsPreferences),
            snapshots: cashAccounts, onClose: {}, onAdvanced: {}, initialTab: .costs)
            .frame(width: QuickSettingsCard.size.width, height: QuickSettingsCard.size.height)
            .background(.black))
        costsRenderer.scale = 2
        let costsImage = NSBitmapImageRep(cgImage: try XCTUnwrap(costsRenderer.cgImage))
        if FileManager.default.fileExists(atPath: "/tmp/codenotch-label-preview") {
            try XCTUnwrap(costsImage.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/codenotch-label-preview/quick-costs.png"))
        }
        var openedAdvanced = false
        controller.onOpenSettings = { openedAdvanced = true }
        controller.openAdvancedSettings()
        XCTAssertTrue(openedAdvanced)
        XCTAssertFalse(controller.model.quickSettingsOpen)

        let preferences = try XCTUnwrap(controller.model.quickSettingsPreferences)
        QuickSettingsCard.Reading.left.select(in: preferences)
        QuickSettingsCard.selectSize(.small, in: preferences)
        XCTAssertTrue(preferences.showsNotchReadings)
        XCTAssertTrue(preferences.showsRemainingInNotch)
        XCTAssertEqual(preferences.notchSize, .small)
        QuickSettingsCard.Reading.hidden.select(in: preferences)
        XCTAssertFalse(preferences.showsNotchReadings)
        XCTAssertEqual(QuickSettingsCard.Reading.selected(in: preferences), .hidden)
        QuickSettingsCard.Reading.used.select(in: preferences)
        XCTAssertTrue(preferences.showsNotchReadings)
        XCTAssertFalse(preferences.showsRemainingInNotch)

    }

    func testQuickSettingsClearsTextBeforeRetractingAndRevealingRings() async throws {
        let (controller, _) = try foldedController()
        // This test drives the phase transitions itself; outside clicks on
        // the developer's desktop must not close the fixture panel.
        controller.stop()
        defer { controller.stop() }
        let suite = "quick-settings-motion-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        controller.model.quickSettingsPreferences = preferences
        controller.model.surfaceStyle = .solid
        controller.apply(.edgeHover)
        controller.toggleQuickSettings()
        let newSize: NotchSize = preferences.notchSize == .small ? .large : .small
        QuickSettingsCard.selectSize(newSize, in: preferences)
        XCTAssertEqual(preferences.notchSize, newSize)
        XCTAssertTrue(controller.model.quickSettingsOpen)
        controller.apply(.onHover)
        XCTAssertTrue(controller.model.quickSettingsOpen)
        XCTAssertTrue(controller.model.isExpanded)
        controller.apply(.edgeHover)
        XCTAssertTrue(controller.model.quickSettingsOpen)
        XCTAssertTrue(controller.model.isExpanded)
        controller.closeQuickSettings()

        XCTAssertEqual(controller.model.quickSettingsPhase, .clearingText)
        XCTAssertTrue(controller.model.quickSettingsPhase.isExpanded)
        XCTAssertTrue(controller.model.quickSettingsPhase.showsSurface)
        XCTAssertFalse(controller.model.quickSettingsOpen)
        XCTAssertEqual(preferences.notchSize, newSize)
        controller.cursorMoved(at: CGPoint(x: -100, y: -100))
        XCTAssertFalse(controller.foldScheduledForTesting)

        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let rect = geometry(controller.model, size: frame.size).quickSettingsRect
        let renderer = ImageRenderer(content: NotchRootView(model: controller.model)
            .frame(width: frame.width, height: frame.height)
            .environment(\.colorScheme, .dark))
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        // The formerly text-filled centre is now opaque black before the
        // outline moves; no part of the settings card can float over desktop.
        let pixel = try XCTUnwrap(bitmap.colorAt(x: Int(rect.midX * 2), y: Int(rect.midY * 2)))
        let rgb = try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(rgb.alphaComponent, 0.99)
        XCTAssertLessThan(rgb.redComponent + rgb.greenComponent + rgb.blueComponent, 0.03)

        try await Task.sleep(for: .milliseconds(130))
        XCTAssertEqual(controller.model.quickSettingsPhase, .retracting)
        XCTAssertFalse(controller.model.quickSettingsPhase.isExpanded)
        XCTAssertTrue(controller.model.quickSettingsPhase.showsSurface)
        XCTAssertEqual(preferences.notchSize, newSize)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(controller.model.quickSettingsActive)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(controller.model.quickSettingsPhase, .closed)
        XCTAssertFalse(controller.model.quickSettingsPhase.showsSurface)
        XCTAssertEqual(preferences.notchSize, newSize)

        // A quick second gear press during closing should cancel that close.
        controller.toggleQuickSettings()
        controller.closeQuickSettings()
        controller.toggleQuickSettings()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(controller.model.quickSettingsOpen)
    }

    func testScreenshotSelectionRetainsHoverUntilCaptureEnds() throws {
        let (controller, _) = try foldedController()
        defer { controller.stop() }
        controller.apply(.edgeHover)
        controller.model.compactAIHover = true
        controller.model.isExpanded = true
        controller.model.hoveredIndex = 0
        var capturing = true
        controller.screenshotIsActive = { capturing }

        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let outside = CGPoint(x: -100, y: -100)
        let panel = try XCTUnwrap(controller.panelContentViewForTesting?.window)
        controller.cursorMoved(at: outside)
        XCTAssertEqual(controller.model.hoveredIndex, 0)
        XCTAssertTrue(controller.model.isExpanded)
        XCTAssertFalse(controller.foldScheduledForTesting)
        XCTAssertTrue(panel.ignoresMouseEvents)

        let g = geometry(controller.model, size: frame.size)
        let otherRing = g.placement.point(along: controller.model.ringAlong(index: 1, in: controller.model.cellWing),
                                          across: controller.model.notchDrawnDepth / 2)
        controller.cursorMoved(at: otherRing)
        XCTAssertEqual(controller.model.hoveredIndex, 0)
        controller.foldForFullScreen()
        XCTAssertTrue(controller.model.isExpanded)

        capturing = false
        controller.cursorMoved(at: outside)
        XCTAssertTrue(controller.foldScheduledForTesting)
        XCTAssertNil(controller.model.hoveredIndex)
    }

    func testUsageCardHoverSchedulesFoldInRevealAtEdgeMode() throws {
        let (controller, _) = try foldedController()
        defer { controller.stop() }
        controller.apply(.edgeHover)
        controller.model.isExpanded = true
        controller.model.hoveredIndex = 0

        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let g = geometry(controller.model, size: frame.size)
        let notch = CGPoint(x: g.notchRect.midX, y: g.notchRect.midY)
        let card = try XCTUnwrap(g.tooltipRect(index: 0))
        let cardCenter = CGPoint(x: card.midX, y: card.midY)
        XCTAssertFalse(g.liveRect(gripRevealed: false).contains(cardCenter))

        controller.cursorMoved(at: cardCenter)
        XCTAssertTrue(controller.foldScheduledForTesting)

        controller.cursorMoved(at: notch)
        XCTAssertFalse(controller.foldScheduledForTesting)
    }

    func testFoldedPillOpensOnContact() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        controller.cursorMoved(at: CGPoint(x: g.restingRect.midX, y: g.restingRect.midY))
        XCTAssertTrue(controller.model.isExpanded)
    }

    func testBandAroundFoldedPillOpensOnlyAfterTheDwell() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        var now = Date(timeIntervalSinceReferenceDate: 0)
        controller.bandClock = { now }
        let point = bandPoint(g, controller.model)
        XCTAssertTrue(g.pillRect.contains(point))
        XCTAssertFalse(g.restingRect.contains(point))

        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded, "passing through the band opened the notch")
        now += NotchWindowController.bandDwell / 2
        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded)
        now += NotchWindowController.bandDwell
        controller.cursorMoved(at: point)
        XCTAssertTrue(controller.model.isExpanded, "resting in the band no longer opens the notch")
    }

    func testLeavingTheBandStartsTheDwellOver() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        var now = Date(timeIntervalSinceReferenceDate: 0)
        controller.bandClock = { now }
        let point = bandPoint(g, controller.model)
        controller.cursorMoved(at: point)
        controller.cursorMoved(at: CGPoint(x: -500, y: -500))
        now += NotchWindowController.bandDwell * 2
        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded)
    }

    func testClickInTheBandKeepsTheNotchFoldedUntilThePointerLeaves() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        var now = Date(timeIntervalSinceReferenceDate: 0)
        controller.bandClock = { now }
        let point = bandPoint(g, controller.model)
        controller.cursorMoved(at: point)
        controller.pointerPressed()
        now += NotchWindowController.bandDwell * 2
        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded, "a click in the band still opened the notch")

        controller.cursorMoved(at: CGPoint(x: -500, y: -500))
        controller.cursorMoved(at: point)
        now += NotchWindowController.bandDwell * 2
        controller.cursorMoved(at: point)
        XCTAssertTrue(controller.model.isExpanded)
    }

    func testDraggingIntoTheBandKeepsTheNotchFolded() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        var now = Date(timeIntervalSinceReferenceDate: 0)
        controller.bandClock = { now }
        controller.mouseButtonHeld = { true }
        let point = bandPoint(g, controller.model)
        controller.cursorMoved(at: point)
        now += NotchWindowController.bandDwell * 2
        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded, "a drag into the band opened the notch over its target")
    }

    // The pill that opens at once and takes clicks is the pill as drawn, on
    // every edge, floating or not; joined to the hardware notch there is no
    // band, so the whole notch is both.
    func testRestingRectIsTheDrawnPillOnEveryEdgeAndStyle() {
        for edge in NotchEdge.allCases {
            for style in [NotchSurfaceStyle.solid, .dock] {
                for joined in [false, true] where !joined || edge == .top {
                    let m = model(edge: edge, expanded: false)
                    m.surfaceStyle = style
                    m.cutout = joined ? CutoutProximity(depth: 38, overlap: 12, width: 220) : nil
                    let g = geometry(m)
                    if m.mergesWithCutout {
                        XCTAssertEqual(g.restingRect, g.pillRect, "\(edge) \(style)")
                    } else {
                        assertSameRect(g.restingRect, g.notchRect, "\(edge) \(style)")
                        XCTAssertTrue(g.pillRect.contains(g.restingRect), "\(edge) \(style)")
                    }
                    XCTAssertEqual(g.clickRect(gripRevealed: false), g.restingRect)
                    m.isExpanded = true
                    let open = geometry(m)
                    XCTAssertEqual(open.clickRect(gripRevealed: true), open.liveRect(gripRevealed: true))
                }
            }
        }
    }

    // The two are built from the same lengths along different paths, so they
    // can differ in the last bits of a CGFloat.
    private func assertSameRect(_ a: CGRect, _ b: CGRect, _ message: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        for (x, y) in [(a.minX, b.minX), (a.minY, b.minY), (a.width, b.width), (a.height, b.height)] {
            XCTAssertEqual(x, y, accuracy: 0.001, message, file: file, line: line)
        }
    }

    func testFoldedNotchTakesClicksOnlyOnThePill() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        let hosting = try XCTUnwrap(controller.panelContentViewForTesting?.subviews.first
                                   as? NotchHostingView<NotchRootView>)
        controller.cursorMoved(at: bandPoint(g, controller.model))
        XCTAssertEqual(hosting.interactiveRects.first, g.restingRect)
        XCTAssertFalse(g.clickRect(gripRevealed: false).contains(bandPoint(g, controller.model)))
    }

    private func assertPublishedLiveRectIsCurrent(_ controller: NotchWindowController,
                                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let hosting = try XCTUnwrap(controller.panelContentViewForTesting?.subviews.first
                                   as? NotchHostingView<NotchRootView>)
        let m = controller.model
        let p = NotchPlacement(edge: m.edge, panelSize: frame.size)
        let expected = originalNotch(m, p).union(originalHandle(m, p, grip: false))
        XCTAssertEqual(hosting.interactiveRects.first, expected, file: file, line: line)
    }

    #if DEBUG
    func testOneEvaluationReusesWingsAndReducesCardBudgetTraversals() {
        let m = model()
        let p = NotchPlacement(edge: m.edge, panelSize: m.panelSize)
        let outside = CGPoint(x: -1000, y: -1000)
        let oldWings = m.wingEvaluationCount
        let oldCards = m.cardHeightEvaluationCount
        // An expanded, unhovered outside-pointer callback: live check, handle
        // check, then the same live region for AppKit's event mask.
        _ = originalNotch(m, p).union(originalHandle(m, p, grip: false))
        _ = m.isOnOrbHandle(along: (p.along(of: outside) - m.handleWing.lead) / m.sizeScale,
                           across: p.across(of: outside) / m.sizeScale)
        _ = originalNotch(m, p).union(originalHandle(m, p, grip: false))
        let legacyWings = m.wingEvaluationCount - oldWings
        let legacyCards = m.cardHeightEvaluationCount - oldCards
        let newWings = m.wingEvaluationCount
        let newCards = m.cardHeightEvaluationCount
        let g = CursorGeometry(model: m, placement: p)
        _ = g.liveRect(gripRevealed: false)
        _ = g.isOverHandle(outside)
        _ = g.liveRect(gripRevealed: false)
        let reusedWings = m.wingEvaluationCount - newWings
        let reusedCards = m.cardHeightEvaluationCount - newCards
        XCTAssertEqual(reusedWings, 1)
        XCTAssertLessThan(reusedWings, legacyWings)
        XCTAssertLessThan(reusedCards, legacyCards)
    }

    // The evaluation was thrown away and rebuilt whenever the notch had been
    // folded, so a pointer passing near a notch that stayed folded measured
    // it twice per event. Only opening calls onLook; staying folded changes
    // nothing the first evaluation read.
    func testPointerNearTheFoldedNotchMeasuresItOnce() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        // Inside the panel, in its far corner: clear of everything that wakes it.
        let near = CGPoint(x: frame.width - 2, y: frame.height - 2)
        XCTAssertFalse(g.pillRect.contains(near))
        controller.cursorMoved(at: near)
        let before = controller.model.wingEvaluationCount
        controller.cursorMoved(at: near)
        XCTAssertFalse(controller.model.isExpanded)
        XCTAssertEqual(controller.model.wingEvaluationCount - before, 1)
    }

    // Out past the panel the pointer cannot reach anything the folded notch
    // wakes on, so there is nothing to measure — and with a notch on every
    // display, every mouse event is out past all of them but one.
    func testPointerAwayFromTheFoldedNotchDoesNotMeasureIt() throws {
        let (controller, _) = try foldedController()
        defer { controller.stop() }
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        controller.cursorMoved(at: CGPoint(x: frame.width + 300, y: frame.height + 300))
        // Establish the folded, click-through precondition independently of
        // the actual pointer position on the developer's desktop.
        controller.panelContentViewForTesting?.window?.ignoresMouseEvents = true
        let before = controller.model.wingEvaluationCount
        controller.cursorMoved(at: CGPoint(x: frame.width + 400, y: frame.height + 400))
        controller.cursorMoved(at: CGPoint(x: -400, y: -400))
        XCTAssertFalse(controller.model.isExpanded)
        XCTAssertEqual(controller.model.wingEvaluationCount - before, 0)
    }
    #endif

    // What lets an event out past the panel skip measuring a folded notch:
    // nothing the folded notch wakes on or takes clicks on reaches past it.
    func testFoldedHitRegionsStayInsideThePanel() {
        let cutouts: [CutoutProximity?] = [nil,
                                           CutoutProximity(depth: 38, overlap: 12, width: 220),
                                           CutoutProximity(depth: 38, overlap: 20, atTrailingEnd: true, width: 220),
                                           CutoutProximity(depth: 38, overlap: -5, width: 220, joined: false)]
        for edge in NotchEdge.allCases {
            for style in [NotchSurfaceStyle.solid, .dock] {
                for scale in [CGFloat(0.6), 1, 1.4] {
                    for cutout in cutouts where cutout == nil || edge == .top {
                        let m = model(edge: edge, expanded: false)
                        m.surfaceStyle = style
                        m.requestedScale = scale
                        m.cutout = cutout
                        let g = geometry(m)
                        let panel = CGRect(origin: .zero, size: m.panelSize)
                        let label = "\(edge) \(style) \(scale) \(String(describing: cutout))"
                        XCTAssertTrue(panel.contains(g.pillRect), label)
                        XCTAssertTrue(panel.contains(g.restingRect), label)
                    }
                }
            }
        }
    }
}
