import SwiftUI
import Combine

struct ComparePhotos: View {
    let photos: [PhotoFile]
    let root: URL
    let library: LibraryModel
    let close: () -> Void
    @StateObject private var viewport = ComparisonViewport()

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Label("Wheel to zoom · Drag or middle-drag to pan", systemImage: "link")
                Slider(value: Binding(get: { viewport.zoom }, set: { viewport.setZoom($0) }), in: 1...12).frame(width: 180)
                Text(viewport.zoom.formatted(.number.precision(.fractionLength(1))) + "×").monospacedDigit()
                Button("Fit") { viewport.setZoom(1) }
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 2) {
                ForEach(photos) { photo in
                    VStack {
                        ComparisonPane(photo: photo, root: root, adjustments: library.draft(for: photo.id).adjustments,
                                       viewport: viewport)
                        Text(photo.url.lastPathComponent).lineLimit(1)
                    }
                }
            }
        }
        .padding().frame(minWidth: 740, maxWidth: .infinity, minHeight: 410, maxHeight: .infinity)
    }
}

private struct ComparisonPane: View {
    let photo: PhotoFile
    let root: URL
    let adjustments: PhotoAdjustments
    let viewport: ComparisonViewport
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black
            if let image {
                ComparisonCanvas(image: image, viewport: viewport)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if failed { Text("Preview unavailable").foregroundStyle(.white) }
            else { ProgressView().tint(.white) }
        }
        .clipped()
        .task(id: photo) {
            image = await DevelopRenderer.shared.render(photo: photo, root: root, fullSize: true, adjustments: adjustments, includeHistogram: false)?.image
            failed = image == nil
        }
    }
}

// Both panes share one normalized center, even when the images have different aspects.
@MainActor private final class ComparisonViewport: ObservableObject {
    @Published private(set) var zoom = 1.0
    @Published private(set) var center = CGPoint(x: 0.5, y: 0.5)

    func setZoom(_ value: CGFloat, offset: CGPoint = .zero, from visibleCenter: CGPoint? = nil) {
        let next = min(12, max(1, value))
        guard next != zoom else { return }
        let factor = 1 - zoom / next
        zoom = next
        shift(from: visibleCenter, x: offset.x * factor, y: offset.y * factor)
    }

    func shift(from visibleCenter: CGPoint? = nil, x: CGFloat, y: CGFloat) {
        let edge = 0.5 / zoom
        let base = visibleCenter ?? center
        let next = CGPoint(x: min(1-edge, max(edge, base.x+x)),
                         y: min(1-edge, max(edge, base.y+y)))
        if center != next { center = next }
    }
}

// Draw and handle input on the same native surface. Never capture a pre-resize frame.
private struct ComparisonCanvas: NSViewRepresentable {
    let image: CGImage
    @ObservedObject var viewport: ComparisonViewport

    func makeNSView(context: Context) -> CanvasView {
        let view = CanvasView()
        view.clipsToBounds = true
        return view
    }
    func updateNSView(_ view: CanvasView, context: Context) {
        view.viewport = viewport
        view.bitmap = image
        view.needsDisplay = true
    }

    final class CanvasView: NSView {
        var bitmap: CGImage?
        var viewport: ComparisonViewport?
        private var lastPoint: NSPoint?

        override var isOpaque: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
        private var photoRect: NSRect {
            guard let bitmap, let viewport, !bounds.isEmpty else { return .zero }
            let size = CGSize(width: bitmap.width, height: bitmap.height)
            let scale = viewport.zoom * min(bounds.width/size.width, bounds.height/size.height)
            let w = size.width * scale, h = size.height * scale
            // Keep letterboxed axes centered and stop at the visible edges on each pane.
            func origin(_ extent: CGFloat, _ length: CGFloat, _ center: CGFloat) -> CGFloat {
                let inset = (extent - length) / 2
                return inset >= 0 ? inset : min(0, max(extent - length, extent / 2 - center * length))
            }
            return NSRect(x: bounds.minX + origin(bounds.width, w, viewport.center.x),
                          y: bounds.minY + origin(bounds.height, h, viewport.center.y),
                          width: w, height: h)
        }
        override func draw(_ dirtyRect: NSRect) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSBezierPath(rect: bounds).addClip()
            NSColor.black.setFill()
            bounds.fill()
            let rect = photoRect
            let visible = rect.intersection(bounds)
            guard !visible.isEmpty, let bitmap, let context = NSGraphicsContext.current?.cgContext else { return }
            // Crop before scaling. CGImage rows start at the top, AppKit coordinates at the bottom.
            let scale = rect.width / CGFloat(bitmap.width)
            let pixels = CGRect(x: (visible.minX - rect.minX) / scale,
                                y: (rect.maxY - visible.maxY) / scale,
                                width: visible.width / scale, height: visible.height / scale)
                .integral.intersection(CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
            guard let crop = bitmap.cropping(to: pixels) else { return }
            context.interpolationQuality = scale > 1 ? .medium : .high
            context.draw(crop, in: CGRect(x: rect.minX + pixels.minX * scale,
                                          y: rect.maxY - pixels.maxY * scale,
                                          width: pixels.width * scale, height: pixels.height * scale))
        }
        // Use the actual displayed center after edge clamping or a window resize.
        private func visibleCenter(in rect: CGRect) -> CGPoint {
            CGPoint(x: (bounds.midX - rect.minX) / rect.width, y: (bounds.midY - rect.minY) / rect.height)
        }
        override func scrollWheel(with event: NSEvent) {
            let rect = photoRect
            guard let viewport, !rect.isEmpty, event.scrollingDeltaY != 0 else { return }
            let cursor = convert(event.locationInWindow, from: nil)
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.008 : 0.12)
            viewport.setZoom(viewport.zoom * exp(min(0.25, max(-0.25, delta))),
                             offset: CGPoint(x: (cursor.x-bounds.midX)/rect.width,
                                             y: (cursor.y-bounds.midY)/rect.height),
                             from: visibleCenter(in: rect))
        }
        private func begin(_ event: NSEvent) {
            lastPoint = convert(event.locationInWindow, from: nil)
            NSCursor.closedHand.set()
        }
        private func drag(_ event: NSEvent) {
            let rect = photoRect
            guard let start = lastPoint, !rect.isEmpty else { return }
            let point = convert(event.locationInWindow, from: nil)
            lastPoint = point
            viewport?.shift(from: visibleCenter(in: rect), x: (start.x-point.x)/rect.width, y: (start.y-point.y)/rect.height)
        }
        private func end() { lastPoint = nil; NSCursor.openHand.set() }
        override func mouseDown(with event: NSEvent) { begin(event) }
        override func mouseDragged(with event: NSEvent) { drag(event) }
        override func mouseUp(with event: NSEvent) { end() }
        override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { begin(event) } }
        override func otherMouseDragged(with event: NSEvent) { if event.buttonNumber == 2 { drag(event) } }
        override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { end() } }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }
}
