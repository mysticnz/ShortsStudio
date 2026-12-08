import SwiftUI
import MetalKit
import CoreImage

final class PreviewRenderTarget: ObservableObject {
    private weak var mtkView: MTKView?
    private let ciContext: CIContext
    private var commandQueue: MTLCommandQueue?
    private var latestImage: CIImage?
    private let lock = NSLock()

    init(ciContext: CIContext, mtlDevice: MTLDevice?) {
        self.ciContext = ciContext
        self.commandQueue = mtlDevice?.makeCommandQueue()
    }

    func attach(_ view: MTKView) {
        self.mtkView = view
    }

    func updateFrame(_ image: CIImage) {
        lock.lock()
        latestImage = image
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.mtkView?.setNeedsDisplay()
        }
    }

    func draw(in view: MTKView) {
        lock.lock()
        let image = latestImage
        lock.unlock()

        guard let image,
              let commandQueue,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }

        let targetBounds = CGRect(origin: .zero, size: drawableSize)
        let scale = min(
            drawableSize.width / max(image.extent.width, 1),
            drawableSize.height / max(image.extent.height, 1)
        )
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (drawableSize.width - scaled.extent.width) / 2 - scaled.extent.minX
        let dy = (drawableSize.height - scaled.extent.height) / 2 - scaled.extent.minY
        let centered = scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))

        ciContext.render(
            centered,
            to: drawable.texture,
            commandBuffer: commandBuffer,
            bounds: targetBounds,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

struct MetalPreviewView: UIViewRepresentable {
    let target: PreviewRenderTarget
    let mtlDevice: MTLDevice?

    func makeCoordinator() -> Coordinator {
        Coordinator(target: target)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: mtlDevice ?? MTLCreateSystemDefaultDevice())
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.05, green: 0.07, blue: 0.10, alpha: 1)
        view.delegate = context.coordinator
        target.attach(view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    final class Coordinator: NSObject, MTKViewDelegate {
        let target: PreviewRenderTarget

        init(target: PreviewRenderTarget) {
            self.target = target
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            target.draw(in: view)
        }
    }
}
