import AppKit
import CoreVideo
import SwiftUI
import VideoToolbox

final class PlayerVideoView: NSView {
    private let pictureLayer = CALayer()
    private var pixelWidth = 0
    private var pixelHeight = 0
    private var pixelAspect: CGFloat = 1
    private var rotation = 0.0
    var onSingleClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    private var singleClick: DispatchWorkItem?
    private var transfer: VTPixelTransferSession?
    /// Two surfaces, used in turn. The layer keeps the previous image if
    /// contents is set to the same surface again.
    private var displayBuffers: [CVPixelBuffer?] = [nil, nil]
    private var displaySlot = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        pictureLayer.contentsGravity = .resize
        pictureLayer.magnificationFilter = .linear
        pictureLayer.minificationFilter = .trilinear
        pictureLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer?.addSublayer(pictureLayer)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func present(image: CGImage?, buffer: CVPixelBuffer?, pixelAspect: Double, rotation: Double) {
        if let buffer, copiedSurface(from: buffer) {
            pixelWidth = CVPixelBufferGetWidth(buffer)
            pixelHeight = CVPixelBufferGetHeight(buffer)
        } else if let image {
            pictureLayer.contents = image
            pixelWidth = image.width
            pixelHeight = image.height
        }
        self.pixelAspect = CGFloat(pixelAspect > 0 ? pixelAspect : 1)
        self.rotation = rotation
        layoutPicture()
    }

    /// Copies a hardware frame into a BGRA surface the layer can draw.
    /// The copy stays on the GPU. A full-size CPU image cannot keep up with 4K.
    private func copiedSurface(from buffer: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return false }
        let slot = displaySlot
        if !fits(displayBuffers[slot], width: width, height: height) {
            guard let created = makeDisplayBuffer(width: width, height: height) else { return false }
            displayBuffers[slot] = created
        }
        if transfer == nil {
            var session: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session) == noErr,
                  let session else { return false }
            transfer = session
        }
        guard let transfer, let destination = displayBuffers[slot],
              VTPixelTransferSessionTransferImage(transfer, from: buffer, to: destination) == noErr,
              let surface = CVPixelBufferGetIOSurface(destination)?.takeUnretainedValue() else {
            return false
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pictureLayer.contents = surface
        CATransaction.commit()
        displaySlot = 1 - slot
        return true
    }

    private func fits(_ buffer: CVPixelBuffer?, width: Int, height: Int) -> Bool {
        guard let buffer else { return false }
        return CVPixelBufferGetWidth(buffer) == width && CVPixelBufferGetHeight(buffer) == height
    }

    private func makeDisplayBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let attrs = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ] as CFDictionary
        var created: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &created
        ) == kCVReturnSuccess else { return nil }
        return created
    }

    func clear() {
        pictureLayer.contents = nil
        displayBuffers = [nil, nil]
        displaySlot = 0
        pixelWidth = 0
        pixelHeight = 0
    }

    override func layout() {
        super.layout()
        layer?.frame = bounds
        layoutPicture()
    }

    override func mouseUp(with event: NSEvent) {
        if event.clickCount > 2 {
            singleClick?.cancel()
            return
        }
        if event.clickCount == 2 {
            singleClick?.cancel()
            onDoubleClick?()
            return
        }
        singleClick?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onSingleClick?()
        }
        singleClick = work
        let delay = NSEvent.doubleClickInterval
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func layoutPicture() {
        guard pixelWidth > 0, pixelHeight > 0, bounds.width > 1, bounds.height > 1 else { return }
        var degrees = rotation.truncatingRemainder(dividingBy: 360)
        if degrees < 0 { degrees += 360 }
        let snapped = (degrees / 90).rounded() * 90
        if abs(snapped - degrees) < 5 { degrees = snapped.truncatingRemainder(dividingBy: 360) }
        let quarter = abs(degrees - 90) < 1 || abs(degrees - 270) < 1
        let pictureWidth = CGFloat(pixelWidth) * pixelAspect
        let pictureHeight = CGFloat(pixelHeight)
        let displayWidth = quarter ? pictureHeight : pictureWidth
        let displayHeight = quarter ? pictureWidth : pictureHeight
        guard displayWidth > 0, displayHeight > 0 else { return }
        let scale = min(bounds.width / displayWidth, bounds.height / displayHeight)
        let fittedWidth = displayWidth * scale
        let fittedHeight = displayHeight * scale
        let layerWidth = quarter ? fittedHeight : fittedWidth
        let layerHeight = quarter ? fittedWidth : fittedHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pictureLayer.bounds = CGRect(x: 0, y: 0, width: layerWidth, height: layerHeight)
        pictureLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        pictureLayer.transform = CATransform3DMakeRotation(degrees * .pi / 180, 0, 0, 1)
        CATransaction.commit()
    }
}

struct VideoSurface: NSViewRepresentable {
    let model: PlayerModel

    func makeNSView(context: Context) -> PlayerVideoView {
        let view = PlayerVideoView()
        model.attach(videoView: view)
        return view
    }

    func updateNSView(_ nsView: PlayerVideoView, context: Context) {
        model.attach(videoView: nsView)
        nsView.onSingleClick = { [weak model] in model?.togglePlay() }
        nsView.onDoubleClick = { [weak model] in model?.toggleFullScreen() }
    }
}
