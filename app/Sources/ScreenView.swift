// SPDX-License-Identifier: GPL-2.0-only
import AppKit

/// The Zune's screen.  The mouse and scrolling are a finger on it; it also
/// takes keys and dropped files.
final class ScreenView: NSView {
    static let size = NSSize(width: 272, height: 480)

    var onButton: ((ZuneButton, Bool) -> Void)?
    /// A finger, at 0...1 from the Zune's own top left; nil when lifted.
    var onTouch: ((CGPoint?, _ isNew: Bool) -> Void)?
    var onPinch: (((CGPoint, CGPoint)?, _ isNew: Bool) -> Void)?
    var onDrop: (([URL]) -> Void)?

    /// Quarter turns clockwise, as the Zune is held.
    var turns = 0 { didSet { needsDisplay = true } }

    private var image: CGImage?
    private var held: [UInt16: ZuneButton] = [:]
    private var isTouching = false
    /// Half the distance of the two fingers of a pinch, in heights of the Zune's screen
    private var pinch: (center: CGPoint, half: CGFloat)?
    /// Where scrolling has put its finger, or would: it goes down once it is clearly
    /// dragging, as the Zune takes a short, slow touch for a tap
    private var scroll: (start: CGPoint, finger: CGPoint, target: CGPoint, isDown: Bool)?
    private var scrollTimer: Timer?
    private var magnified: CGFloat = 0
    private var isDropTarget = false { didSet { needsDisplay = true } }
    private var notice: NoticeHost?

    /// Covers the screen with a message; nil fades it out.
    func show(notice text: String?, isBusy: Bool = false) {
        let old = notice
        notice = nil
        if let text {
            let new = NoticeHost(rootView: NoticeView(text: text, isBusy: isBusy))
            new.sizingOptions = []
            new.frame = bounds
            new.autoresizingMask = [.width, .height]
            addSubview(new)
            notice = new
            old?.removeFromSuperview()
        } else if let old {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.6
                old.animator().alphaValue = 0
            } completionHandler: {
                old.removeFromSuperview()
            }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Zune screen")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func show(_ picture: CGImage?) {
        image = picture
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(.black)
        context.fill(bounds)
        if let image {
            // Whole multiples stay sharp; other sizes are smoothed.
            let isSideways = turns % 2 == 1
            let scale = convertToBacking(bounds).width / CGFloat(isSideways ? image.height : image.width)
            context.interpolationQuality = scale == scale.rounded() ? .none : .high
            context.saveGState()
            context.translateBy(x: bounds.midX, y: bounds.midY)
            context.rotate(by: -.pi / 2 * CGFloat(turns))
            let size = isSideways ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
            context.draw(image, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
            context.restoreGState()
        }
        if isDropTarget {
            label("Drop to add to your Zune", in: context)
        }
    }

    private func label(_ text: String, in context: CGContext) {
        context.setFillColor(CGColor(gray: 0, alpha: 0.78))
        context.fill(bounds)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let string = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: max(11, min(bounds.width, bounds.height) / 17), weight: .medium),
            .foregroundColor: NSColor.white, .paragraphStyle: style,
        ])
        let box = bounds.insetBy(dx: bounds.width * 0.09, dy: 0)
        let height = string.boundingRect(with: NSSize(width: box.width, height: .infinity),
                                         options: .usesLineFragmentOrigin).height
        string.draw(with: NSRect(x: box.minX, y: bounds.midY - height / 2, width: box.width, height: height),
                    options: .usesLineFragmentOrigin)
    }

    // MARK: Buttons

    private func button(for event: NSEvent) -> ZuneButton? {
        switch event.keyCode {
        case 122, 115, 53, 4: return .home          // F1, Home, Esc, H
        case 120, 119, 49, 46: return .media        // F2, End, Space, M
        case 118, 35: return .power                 // F4, P
        default: return nil
        }
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let button = button(for: event) else { return super.keyDown(with: event) }
        if !event.isARepeat {
            held[event.keyCode] = button
            onButton?(button, true)
        }
    }

    override func keyUp(with event: NSEvent) {
        if let button = held.removeValue(forKey: event.keyCode) { onButton?(button, false) }
    }

    /// Key-up events go elsewhere once the window is not in front.
    func releaseAll() {
        held.values.forEach { onButton?($0, false) }
        held = [:]
        if isTouching { onTouch?(nil, false) }
        isTouching = false
        endScroll()
        endPinch()
    }

    override func resignFirstResponder() -> Bool {
        releaseAll()
        return super.resignFirstResponder()
    }

    // MARK: Touch

    /// The place on the Zune's screen under a point of this view.
    private func place(_ point: CGPoint) -> CGPoint {
        let x = point.x / bounds.width, y = 1 - point.y / bounds.height
        switch turns {
        case 1: return CGPoint(x: y, y: 1 - x)
        case 2: return CGPoint(x: 1 - x, y: 1 - y)
        case 3: return CGPoint(x: 1 - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        endScroll()
        endPinch()
        isTouching = true
        onTouch?(place(convert(event.locationInWindow, from: nil)), true)
    }

    override func mouseDragged(with event: NSEvent) {
        if isTouching { onTouch?(place(convert(event.locationInWindow, from: nil)), false) }
    }

    override func mouseUp(with event: NSEvent) {
        if isTouching { onTouch?(nil, false) }
        isTouching = false
    }

    /// The Zune takes anything shorter than about 24 of its pixels for a tap.
    private var shortestDrag: CGFloat { max(bounds.width, bounds.height) * 26 / 480 }

    /// Scrolling drags a finger along from where the pointer is.
    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty, !isTouching, pinch == nil else { return }
        if event.phase == .ended || event.phase == .cancelled { return endScroll() }
        let isWheel = event.phase.isEmpty
        // One notch of a wheel is a little more than the shortest drag.
        let unit = event.hasPreciseScrollingDeltas ? 1 : shortestDrag * 1.2
        let step = CGPoint(x: event.scrollingDeltaX * unit, y: -event.scrollingDeltaY * unit)
        guard step != .zero else { return }
        let start = convert(event.locationInWindow, from: nil)
        var now = scroll ?? (start, start, start, false)
        now.target.x += step.x
        now.target.y += step.y
        scroll = now
        scrollTimer?.invalidate()
        if isWheel {
            // A wheel turns in jumps, without saying when it stops: glide after it.
            scrollTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.glide() }
            }
        } else {
            moveScroll(to: now.target)
            scrollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.endScroll() }
            }
        }
    }

    private func glide() {
        guard let now = scroll else { return endScroll() }
        let left = CGPoint(x: now.target.x - now.finger.x, y: now.target.y - now.finger.y)
        if hypot(left.x, left.y) < 1 { return endScroll() }
        moveScroll(to: CGPoint(x: now.finger.x + left.x * 0.3, y: now.finger.y + left.y * 0.3))
    }

    private func moveScroll(to point: CGPoint) {
        guard var now = scroll else { return }
        now.finger = point
        let isDrag = hypot(point.x - now.start.x, point.y - now.start.y) >= shortestDrag
        if !now.isDown && isDrag {
            onTouch?(place(now.start), true)
            now.isDown = true
        }
        if now.isDown { onTouch?(place(point), false) }
        scroll = now
    }

    private func endScroll() {
        scrollTimer?.invalidate()
        if scroll?.isDown == true { onTouch?(nil, false) }
        scroll = nil
    }

    /// Pinching the trackpad pinches the Zune's screen around the pointer.
    override func magnify(with event: NSEvent) {
        if event.phase == .began { magnified = 0 }
        if event.phase == .ended || event.phase == .cancelled { return endPinch() }
        // Two scrolling fingers also pinch a little.
        guard !isTouching, scroll?.isDown != true, event.magnification != 0 else { return }
        magnified += event.magnification
        guard pinch != nil || abs(magnified) > 0.03 else { return }
        endScroll()
        let widest: CGFloat = 0.42, closest: CGFloat = 0.05
        if var now = pinch {
            now.half *= max(1 + event.magnification, 0.2)
            // At the end of the way: take the fingers off and start again
            if now.half <= widest && now.half >= closest {
                pinch = now
                onPinch?(fingers(now), false)
                return
            }
            now.half = min(max(now.half, closest), widest)
            onPinch?(fingers(now), false)
            endPinch()
        }
        let point = place(convert(event.locationInWindow, from: nil))
        let start = (center: CGPoint(x: min(max(point.x, 0.05), 0.95), y: min(max(point.y, 0.05), 0.95)),
                     half: event.magnification > 0 ? closest * 1.6 : widest * 0.8)
        pinch = start
        onPinch?(fingers(start), true)
    }

    /// One finger above the center and one below, moved as needed to stay on the screen.
    private func fingers(_ pinch: (center: CGPoint, half: CGFloat)) -> (CGPoint, CGPoint) {
        let y = min(max(pinch.center.y, pinch.half + 0.02), 0.98 - pinch.half)
        return (CGPoint(x: pinch.center.x, y: y - pinch.half), CGPoint(x: pinch.center.x, y: y + pinch.half))
    }

    private func endPinch() {
        if pinch != nil { onPinch?(nil, false) }
        pinch = nil
    }

    // MARK: Dropping files

    private func urls(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isDropTarget = !urls(sender).isEmpty
        return isDropTarget ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { isDropTarget = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { isDropTarget = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = urls(sender)
        onDrop?(files)
        return !files.isEmpty
    }
}
