import Foundation
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import UIKit

final class CompositorEngine {
    let canvasSize = CGSize(width: 1080, height: 1920)
    let mtlDevice: MTLDevice?
    let ciContext: CIContext

    private var cachedImageURL: URL?
    private var cachedImage: CIImage?

    private var activeVideoURL: URL?
    private var videoPlayer: AVPlayer?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var loopObserver: Any?
    private var lastVideoCIImage: CIImage?

    private var introPlayer: AVPlayer?
    private var introOutput: AVPlayerItemVideoOutput?
    private var introEndObserver: Any?
    private var lastIntroCIImage: CIImage?
    private var fallbackIntroCIImage: CIImage?

    private var topicStartTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    init() {
        let device = MTLCreateSystemDefaultDevice()
        self.mtlDevice = device
        if let device {
            self.ciContext = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .priorityRequestLow: false
            ])
        } else {
            self.ciContext = CIContext()
        }
    }

    deinit {
        stopBrollPlayer()
        stopIntroPlayback()
    }

    func preloadIntroPoster(url: URL) {
        Task.detached(priority: .utility) { [weak self] in
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            if let cgImg = try? await gen.image(at: .zero).image {
                let ci = CIImage(cgImage: cgImg)
                self?.fallbackIntroCIImage = ci
            }
        }
    }

    func startIntroPlayback(url: URL, onFinished: @escaping () -> Void) {
        stopIntroPlayback()

        let item = AVPlayerItem(url: url)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)

        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .pause

        introEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.stopIntroPlayback()
            onFinished()
        }

        self.introOutput = output
        self.introPlayer = player
        self.lastIntroCIImage = fallbackIntroCIImage

        DispatchQueue.main.async {
            player.play()
        }
    }

    func stopIntroPlayback() {
        if let obs = introEndObserver {
            NotificationCenter.default.removeObserver(obs)
            introEndObserver = nil
        }
        introPlayer?.pause()
        introPlayer = nil
        introOutput = nil
        lastIntroCIImage = nil
    }

    func updateActiveTopic(_ topic: TopicItem) {
        topicStartTime = CFAbsoluteTimeGetCurrent()

        switch topic.mediaKind {
        case .none:
            stopBrollPlayer()
            cachedImageURL = nil
            cachedImage = nil
        case .image:
            stopBrollPlayer()
            if topic.mediaURL != cachedImageURL {
                cachedImageURL = topic.mediaURL
                if let url = topic.mediaURL,
                   let data = try? Data(contentsOf: url),
                   let uiImage = UIImage(data: data) {
                    cachedImage = CIImage(image: uiImage)?.oriented(forExifOrientation: Int32(uiImage.imageOrientation.exifOrientation))
                } else {
                    cachedImage = nil
                }
            }
        case .video:
            cachedImageURL = nil
            cachedImage = nil
            if topic.mediaURL != activeVideoURL {
                startBrollPlayer(url: topic.mediaURL)
            }
        }
    }

    private func startBrollPlayer(url: URL?) {
        stopBrollPlayer()
        guard let url else { return }
        activeVideoURL = url

        let item = AVPlayerItem(url: url)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)

        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none

        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak player] _ in
            player?.seek(to: .zero)
            player?.play()
        }

        self.videoOutput = output
        self.videoPlayer = player
        DispatchQueue.main.async {
            player.play()
        }
    }

    private func stopBrollPlayer() {
        if let obs = loopObserver {
            NotificationCenter.default.removeObserver(obs)
            loopObserver = nil
        }
        videoPlayer?.pause()
        videoPlayer = nil
        videoOutput = nil
        activeVideoURL = nil
        lastVideoCIImage = nil
    }

    func composeFrame(
        cameraPixelBuffer: CVPixelBuffer,
        maskPixelBuffer: CVPixelBuffer?,
        topic: TopicItem,
        globalLayout: LayoutMode,
        cutoutScale: CGFloat,
        cutoutPosition: CutoutPosition,
        edgePolishEnabled: Bool = true,
        edgeTighten: Float = 1.2,
        cutoutShadowEnabled: Bool = true,
        isPlayingIntro: Bool = false
    ) -> CIImage {
        if isPlayingIntro {
            return composeIntroFrame()
        }

        let effectiveLayout = topic.layoutOverride ?? globalLayout
        let cameraImage = CIImage(cvPixelBuffer: cameraPixelBuffer)
        let mediaImage = currentBackgroundMedia(for: topic)

        let segmentedPerson: CIImage
        if let maskBuffer = maskPixelBuffer {
            segmentedPerson = maskedPersonImage(
                camera: cameraImage,
                maskBuffer: maskBuffer,
                edgePolishEnabled: edgePolishEnabled,
                edgeTighten: edgeTighten
            )
        } else {
            segmentedPerson = cameraImage
        }

        switch effectiveLayout {
        case .floatingCutout:
            return composeFloatingLayout(
                backgroundMedia: mediaImage,
                topic: topic,
                person: segmentedPerson,
                hasMask: maskPixelBuffer != nil,
                cutoutScale: cutoutScale,
                cutoutPosition: cutoutPosition,
                shadowEnabled: cutoutShadowEnabled
            )
        case .split6040:
            return composeSplitLayout(
                backgroundMedia: mediaImage,
                topic: topic,
                person: segmentedPerson
            )
        }
    }

    private func composeIntroFrame() -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        if let output = introOutput, let item = introPlayer?.currentItem {
            let itemTime = item.currentTime()
            if output.hasNewPixelBuffer(forItemTime: itemTime),
               let px = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
                lastIntroCIImage = CIImage(cvPixelBuffer: px)
            }
        }
        if let introImg = lastIntroCIImage ?? fallbackIntroCIImage {
            return aspectFill(introImg, into: canvasRect)
        }
        return defaultBackdrop().cropped(to: canvasRect)
    }

    private func currentBackgroundMedia(for topic: TopicItem) -> CIImage? {
        switch topic.mediaKind {
        case .none:
            return nil
        case .image:
            return cachedImage
        case .video:
            guard let output = videoOutput, let item = videoPlayer?.currentItem else {
                return lastVideoCIImage
            }
            let itemTime = item.currentTime()
            if output.hasNewPixelBuffer(forItemTime: itemTime),
               let px = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
                lastVideoCIImage = CIImage(cvPixelBuffer: px)
            }
            return lastVideoCIImage
        }
    }

    private func maskedPersonImage(
        camera: CIImage,
        maskBuffer: CVPixelBuffer,
        edgePolishEnabled: Bool,
        edgeTighten: Float
    ) -> CIImage {
        let rawMask = CIImage(cvPixelBuffer: maskBuffer)
        let scaleX = camera.extent.width / max(rawMask.extent.width, 1)
        let scaleY = camera.extent.height / max(rawMask.extent.height, 1)
        var refinedMask = rawMask
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .cropped(to: camera.extent)

        if edgePolishEnabled {
            // 1. Edge-aware guided upsampling snaps mask edges to actual hair/shirt/glasses boundaries on M2 GPU
            if let guided = CIFilter(name: "CIGuidedFilter") {
                guided.setValue(refinedMask, forKey: kCIInputImageKey)
                guided.setValue(camera, forKey: "inputGuideImage")
                guided.setValue(5.0, forKey: kCIInputRadiusKey)
                guided.setValue(0.004, forKey: "inputEpsilon")
                if let out = guided.outputImage {
                    refinedMask = out.cropped(to: camera.extent)
                }
            }

            // 2. Slight morphological erosion removes bright wall/background halo pixels
            if edgeTighten > 0.05 {
                let erode = CIFilter.morphologyMinimum()
                erode.inputImage = refinedMask.clampedToExtent()
                erode.radius = edgeTighten
                if let out = erode.outputImage {
                    refinedMask = out.cropped(to: camera.extent)
                }
            }

            // 3. Soften 0.8px and clamp to [0, 1]
            let clamp = CIFilter.colorClamp()
            clamp.inputImage = refinedMask.clampedToExtent().applyingGaussianBlur(sigma: 0.8).cropped(to: camera.extent)
            clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
            clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
            refinedMask = clamp.outputImage ?? refinedMask
        } else {
            refinedMask = refinedMask
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 1.5)
                .cropped(to: camera.extent)
        }

        let transparentBG = CIImage(color: .clear).cropped(to: camera.extent)
        let blend = CIFilter.blendWithMask()
        blend.inputImage = camera
        blend.backgroundImage = transparentBG
        blend.maskImage = refinedMask
        return blend.outputImage ?? camera
    }

    private func composeFloatingLayout(
        backgroundMedia: CIImage?,
        topic: TopicItem,
        person: CIImage,
        hasMask: Bool,
        cutoutScale: CGFloat,
        cutoutPosition: CutoutPosition,
        shadowEnabled: Bool
    ) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        var base = defaultBackdrop().cropped(to: canvasRect)

        if let media = backgroundMedia {
            // Blurred aspect-fill base + movable/scalable crisp foreground
            let blurred = aspectFill(media, into: canvasRect)
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 28)
                .cropped(to: canvasRect)
                .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.18])
            let crisp = placeMedia(
                media,
                baseRect: canvasRect.insetBy(dx: 24, dy: 140),
                topic: topic
            )
            base = crisp.composited(over: blurred).cropped(to: canvasRect)
        }

        if hasMask {
            let targetHeight = canvasSize.height * (0.36 + cutoutScale * 0.28)
            let scale = targetHeight / max(person.extent.height, 1)
            let scaled = person.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let extent = scaled.extent

            let xOffset: CGFloat
            switch cutoutPosition {
            case .bottomLeft:
                xOffset = 30 - extent.minX
            case .bottomCenter:
                xOffset = (canvasSize.width - extent.width) / 2 - extent.minX
            case .bottomRight:
                xOffset = (canvasSize.width - extent.width - 30) - extent.minX
            }
            let yOffset = -extent.minY
            let positioned = scaled.transformed(by: CGAffineTransform(translationX: xOffset, y: yOffset))

            if shadowEnabled {
                let shadow = positioned
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.45)
                    ])
                    .applyingGaussianBlur(sigma: 10)
                    .transformed(by: CGAffineTransform(translationX: 0, y: -4))
                return positioned.composited(over: shadow).composited(over: base).cropped(to: canvasRect)
            }
            return positioned.composited(over: base).cropped(to: canvasRect)
        } else {
            let filledCam = aspectFill(person, into: canvasRect)
            return filledCam.composited(over: base).cropped(to: canvasRect)
        }
    }

    private func composeSplitLayout(
        backgroundMedia: CIImage?,
        topic: TopicItem,
        person: CIImage
    ) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        let splitY = canvasSize.height * 0.40 // Bottom 40% (0...768) = presenter, Top 60% = media
        let topRect = CGRect(x: 0, y: splitY, width: canvasSize.width, height: canvasSize.height - splitY)
        let bottomRect = CGRect(x: 0, y: 0, width: canvasSize.width, height: splitY)

        // Sleek dark slate studio backdrop
        var composite = defaultBackdrop().cropped(to: canvasRect)

        // Bottom 40%: Presenter centered on subtle studio gradient
        let presenterBackdrop = CIImage(color: CIColor(red: 0.07, green: 0.09, blue: 0.13, alpha: 1))
            .cropped(to: bottomRect)
        composite = presenterBackdrop.composited(over: composite)

        let scale = max(bottomRect.height / max(person.extent.height, 1), 0.1) * 1.05
        let scaledPerson = person.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let pxOffset = (bottomRect.width - scaledPerson.extent.width) / 2 - scaledPerson.extent.minX
        let pyOffset = -scaledPerson.extent.minY
        let positionedPerson = scaledPerson
            .transformed(by: CGAffineTransform(translationX: pxOffset, y: pyOffset))
            .cropped(to: bottomRect)
        composite = positionedPerson.composited(over: composite)

        // Top 60%: News media card
        if let media = backgroundMedia {
            let cardRect = topRect.insetBy(dx: 36, dy: 44)
            let mediaBlur = aspectFill(media, into: topRect)
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 24)
                .cropped(to: topRect)
                .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.22])
            let mediaCrisp = placeMedia(media, baseRect: cardRect, topic: topic)
                .cropped(to: topRect)
            composite = mediaCrisp.composited(over: mediaBlur).composited(over: composite)
        }

        // Crisp 4px divider line at 60/40 split
        let divider = CIImage(color: CIColor(red: 0.20, green: 0.78, blue: 0.92, alpha: 0.7))
            .cropped(to: CGRect(x: 0, y: splitY - 2, width: canvasSize.width, height: 4))
        return divider.composited(over: composite).cropped(to: canvasRect)
    }

    private func defaultBackdrop() -> CIImage {
        let grad = CIFilter.linearGradient()
        grad.point0 = CGPoint(x: 0, y: 0)
        grad.point1 = CGPoint(x: canvasSize.width, y: canvasSize.height)
        grad.color0 = CIColor(red: 0.05, green: 0.07, blue: 0.11, alpha: 1)
        grad.color1 = CIColor(red: 0.10, green: 0.14, blue: 0.22, alpha: 1)
        return grad.outputImage ?? CIImage(color: CIColor(red: 0.07, green: 0.09, blue: 0.14, alpha: 1))
    }

    private func aspectFill(_ image: CIImage, into rect: CGRect) -> CIImage {
        let ext = image.extent
        guard ext.width > 0, ext.height > 0 else { return image }
        let scale = max(rect.width / ext.width, rect.height / ext.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = rect.midX - scaled.extent.midX
        let dy = rect.midY - scaled.extent.midY
        return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: rect)
    }

    private func placeMedia(_ image: CIImage, baseRect: CGRect, topic: TopicItem) -> CIImage {
        let fitted = aspectFit(image, into: baseRect)
        var kbZoom: CGFloat = 1.0
        if topic.mediaKind == .image && topic.kenBurnsEnabled {
            let elapsed = min(30.0, CFAbsoluteTimeGetCurrent() - topicStartTime)
            kbZoom = 1.0 + CGFloat(elapsed / 30.0) * 0.08
        }

        let totalScale = max(0.2, topic.mediaScale) * kbZoom
        let cx = fitted.extent.midX
        let cy = fitted.extent.midY

        let transform = CGAffineTransform(translationX: -cx, y: -cy)
            .concatenating(CGAffineTransform(scaleX: totalScale, y: totalScale))
            .concatenating(CGAffineTransform(translationX: cx + topic.mediaOffsetX, y: cy + topic.mediaOffsetY))

        return fitted.transformed(by: transform)
    }

    private func aspectFit(_ image: CIImage, into rect: CGRect) -> CIImage {
        let ext = image.extent
        guard ext.width > 0, ext.height > 0 else { return image }
        let scale = min(rect.width / ext.width, rect.height / ext.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = rect.midX - scaled.extent.midX
        let dy = rect.midY - scaled.extent.midY
        return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
    }
}

private extension UIImage.Orientation {
    var exifOrientation: Int {
        switch self {
        case .up: return 1
        case .down: return 3
        case .left: return 8
        case .right: return 6
        case .upMirrored: return 2
        case .downMirrored: return 4
        case .leftMirrored: return 5
        case .rightMirrored: return 7
        @unknown default: return 1
        }
    }
}
