import AppKit

/// The pointer shape for one overlay location. A pure value keeps the choice testable without a
/// live pointer.
enum OverlayCursor: Equatable {
    case arrow
    case crosshair
    case openHand
    case closedHand
    case text
    case resize(SelectionHandle)

    /// Shape while hovering. `hit` is nil before any selection exists.
    static func hovering(tool: AnnotationTool, hit: SelectionHit?) -> OverlayCursor {
        guard let hit else { return .crosshair }
        guard tool == .select else {
            // Annotation gestures only start inside the selection.
            guard hit.isInside else { return .arrow }
            return tool == .text ? .text : .crosshair
        }
        switch hit {
        case let .handle(handle): return .resize(handle)
        case .body: return .openHand
        case .outside: return .crosshair
        }
    }

    /// Shape held for a whole drag, even when the pointer outruns the edge it is moving.
    static func dragging(tool: AnnotationTool, hit: SelectionHit) -> OverlayCursor {
        guard tool == .select else { return tool == .text ? .text : .crosshair }
        switch hit {
        case let .handle(handle): return .resize(handle)
        case .body: return .closedHand
        case .outside: return .crosshair
        }
    }

    @MainActor var nsCursor: NSCursor {
        switch self {
        case .arrow: .arrow
        case .crosshair: .crosshair
        case .openHand: .openHand
        case .closedHand: .closedHand
        case .text: .iBeam
        case let .resize(handle): Self.resizeCursor(for: handle)
        }
    }

    @MainActor private static func resizeCursor(for handle: SelectionHandle) -> NSCursor {
        switch handle {
        case .top, .bottom: return .resizeUpDown
        case .left, .right: return .resizeLeftRight
        case .topLeft, .bottomRight:
            if #available(macOS 15.0, *) { return .frameResize(position: .topLeft, directions: .all) }
            return fallingDiagonal
        case .topRight, .bottomLeft:
            if #available(macOS 15.0, *) { return .frameResize(position: .topRight, directions: .all) }
            return risingDiagonal
        }
    }

    // macOS 14 has no public diagonal resize cursor, so rotate the horizontal one.
    @MainActor private static let fallingDiagonal = rotatedHorizontalResize(degrees: -45)
    @MainActor private static let risingDiagonal = rotatedHorizontalResize(degrees: 45)

    @MainActor private static func rotatedHorizontalResize(degrees: CGFloat) -> NSCursor {
        let source = NSCursor.resizeLeftRight.image
        let side = ceil(hypot(source.size.width, source.size.height))
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let transform = NSAffineTransform()
            transform.translateX(by: rect.midX, yBy: rect.midY)
            transform.rotate(byDegrees: degrees)
            transform.concat()
            source.draw(in: NSRect(x: -source.size.width / 2, y: -source.size.height / 2, width: source.size.width, height: source.size.height))
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: side / 2, y: side / 2))
    }
}

/// Turns wheel and trackpad scrolling into whole-point stroke-width steps.
struct StrokeWidthScroll {
    static let range: ClosedRange<CGFloat> = 1...40
    /// Trackpad distance per step; a wheel notch is always one step.
    private static let pointsPerStep: CGFloat = 12
    private var remainder: CGFloat = 0

    /// `delta` is positive for a physical scroll up, regardless of the natural-scrolling setting.
    mutating func steps(delta: CGFloat, isPrecise: Bool) -> Int {
        guard delta.isFinite, delta != 0 else { return 0 }
        guard isPrecise else {
            remainder = 0
            return delta > 0 ? 1 : -1
        }
        if remainder * delta < 0 { remainder = 0 }
        remainder += delta
        let steps = (remainder / Self.pointsPerStep).rounded(.towardZero)
        remainder -= steps * Self.pointsPerStep
        return Int(steps)
    }

    static func width(_ width: CGFloat, steppedBy steps: Int) -> CGFloat {
        min(max(width.rounded() + CGFloat(steps), range.lowerBound), range.upperBound)
    }
}
