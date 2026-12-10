import Foundation
import AVFoundation
import CoreImage
import UIKit
import Photos

final class VideoRecorderEngine: ObservableObject {
    @Published var isRecording = false
    @Published var isExporting = false
    @Published var exportProgress: Double = 0
    @Published var lastExportError: String?

    private let writeQueue = DispatchQueue(label: "com.techshorts.writer")
    private let ciContext: CIContext
    private let canvasSize = CGSize(width: 1080, height: 1920)

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionStarted = false
    private var recordingURL: URL?

    init(ciContext: CIContext) {
        self.ciContext = ciContext
    }

    func startRecording() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("take_\(UUID().uuidString).mp4")
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(canvasSize.width),
            AVVideoHeightKey: Int(canvasSize.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 12_000_000,
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let poolAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: Int(canvasSize.width),
            kCVPixelBufferHeightKey as String: Int(canvasSize.height),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: poolAttrs
        )

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true

        if writer.canAdd(vInput) { writer.add(vInput) }
        if writer.canAdd(aInput) { writer.add(aInput) }

        writer.startWriting()

        writeQueue.sync {
            self.assetWriter = writer
            self.videoInput = vInput
            self.audioInput = aInput
            self.pixelBufferAdaptor = adaptor
            self.sessionStarted = false
            self.recordingURL = url
        }

        DispatchQueue.main.async {
            self.isRecording = true
        }
        return url
    }

    func appendVideoFrame(_ ciImage: CIImage, at presentationTime: CMTime) {
        writeQueue.async { [weak self] in
            guard let self,
                  let writer = self.assetWriter,
                  writer.status == .writing,
                  let vInput = self.videoInput,
                  let adaptor = self.pixelBufferAdaptor,
                  let pool = adaptor.pixelBufferPool else { return }

            if !self.sessionStarted {
                writer.startSession(atSourceTime: presentationTime)
                self.sessionStarted = true
            }

            guard vInput.isReadyForMoreMediaData else { return }

            var px: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &px)
            guard status == kCVReturnSuccess, let buffer = px else { return }

            self.ciContext.render(
                ciImage,
                to: buffer,
                bounds: CGRect(origin: .zero, size: self.canvasSize),
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
            adaptor.append(buffer, withPresentationTime: presentationTime)
        }
    }

    func appendAudioSample(_ sampleBuffer: CMSampleBuffer) {
        writeQueue.async { [weak self] in
            guard let self,
                  let writer = self.assetWriter,
                  writer.status == .writing,
                  self.sessionStarted,
                  let aInput = self.audioInput,
                  aInput.isReadyForMoreMediaData else { return }
            aInput.append(sampleBuffer)
        }
    }

    func stopRecording() async -> URL? {
        await withCheckedContinuation { continuation in
            writeQueue.async { [weak self] in
                guard let self, let writer = self.assetWriter, let url = self.recordingURL else {
                    DispatchQueue.main.async { self?.isRecording = false }
                    continuation.resume(returning: nil)
                    return
                }

                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()

                writer.finishWriting {
                    DispatchQueue.main.async {
                        self.isRecording = false
                    }
                    let resultURL = writer.status == .completed ? url : nil
                    self.assetWriter = nil
                    self.videoInput = nil
                    self.audioInput = nil
                    self.pixelBufferAdaptor = nil
                    self.sessionStarted = false
                    continuation.resume(returning: resultURL)
                }
            }
        }
    }

    private struct RenderedCaptionBanner {
        let start: TimeInterval
        let end: TimeInterval
        let image: CIImage
    }

    func exportFinalShort(
        introURL: URL?,
        recordedURL: URL,
        captions: [CaptionChunk],
        burnCaptions: Bool
    ) async throws -> URL {
        await MainActor.run {
            self.isExporting = true
            self.exportProgress = 0.05
            self.lastExportError = nil
        }
        defer {
            Task { @MainActor in
                self.isExporting = false
            }
        }

        // Fast path: intro already baked into live voiceover take & no captions to burn
        if introURL == nil && (!burnCaptions || captions.isEmpty) {
            let outURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("TechShort_\(Int(Date().timeIntervalSince1970)).mp4")
            try? FileManager.default.removeItem(at: outURL)
            try FileManager.default.copyItem(at: recordedURL, to: outURL)
            await MainActor.run { self.exportProgress = 1.0 }
            return outURL
        }

        // Step 1: If non-voiceover Intro Clip needs to be prepended, stitch Intro + Main first
        var baseVideoURL = recordedURL
        var introDurationSeconds: TimeInterval = 0
        if let introURL {
            let (stitchedURL, introDur) = try await stitchIntro(introURL: introURL, onto: recordedURL)
            baseVideoURL = stitchedURL
            introDurationSeconds = introDur
            await MainActor.run { self.exportProgress = 0.35 }
        }

        // Step 2: Burn captions with CoreImage (100% reliable offscreen vs CALayer/CATextLayer)
        guard burnCaptions && !captions.isEmpty else {
            await MainActor.run { self.exportProgress = 1.0 }
            return baseVideoURL
        }

        let banners = await renderCaptionBanners(captions: captions, introOffset: introDurationSeconds)
        guard !banners.isEmpty else {
            await MainActor.run { self.exportProgress = 1.0 }
            return baseVideoURL
        }

        let assetToCaption = AVURLAsset(url: baseVideoURL)
        let videoComposition = AVMutableVideoComposition(
            asset: assetToCaption,
            applyingCIFiltersWithHandler: { [ciContext = self.ciContext] request in
                let source = request.sourceImage
                let t = request.compositionTime.seconds
                if let match = banners.first(where: { t >= $0.start && t <= $0.end }) {
                    let out = match.image.composited(over: source).cropped(to: source.extent)
                    request.finish(with: out, context: ciContext)
                } else {
                    request.finish(with: source, context: ciContext)
                }
            }
        )
        videoComposition.renderSize = canvasSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 60)

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("TechShort_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outURL)

        guard let exporter = AVAssetExportSession(
            asset: assetToCaption,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw NSError(domain: "TechShortsStudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize exporter."])
        }

        exporter.outputURL = outURL
        exporter.outputFileType = .mp4
        exporter.videoComposition = videoComposition
        exporter.shouldOptimizeForNetworkUse = true

        let progressBase = introURL == nil ? 0.05 : 0.35
        let progressTask = Task {
            while !Task.isCancelled && exporter.status == .exporting {
                await MainActor.run {
                    self.exportProgress = progressBase + Double(exporter.progress) * (1.0 - progressBase)
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
        }

        await exporter.export()
        progressTask.cancel()

        if exporter.status == .completed {
            await MainActor.run { self.exportProgress = 1.0 }
            return outURL
        } else {
            let msg = exporter.error?.localizedDescription ?? "Export failed"
            await MainActor.run { self.lastExportError = msg }
            throw exporter.error ?? NSError(domain: "TechShortsStudio", code: 3, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func stitchIntro(introURL: URL, onto recordedURL: URL) async throws -> (URL, TimeInterval) {
        let composition = AVMutableComposition()
        guard let compVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ),
        let compAudioTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw NSError(domain: "TechShortsStudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create composition tracks."])
        }

        var cursor = CMTime.zero
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var introDurationSeconds: TimeInterval = 0

        let introAsset = AVURLAsset(url: introURL)
        let introDuration = try await introAsset.load(.duration)
        let introVideoTracks = try await introAsset.loadTracks(withMediaType: .video)
        let introAudioTracks = try await introAsset.loadTracks(withMediaType: .audio)

        if let vTrack = introVideoTracks.first, introDuration.seconds > 0 {
            let range = CMTimeRange(start: .zero, duration: introDuration)
            try compVideoTrack.insertTimeRange(range, of: vTrack, at: cursor)

            if let aTrack = introAudioTracks.first {
                try? compAudioTrack.insertTimeRange(range, of: aTrack, at: cursor)
            } else {
                compAudioTrack.insertEmptyTimeRange(range)
            }

            let naturalSize = try await vTrack.load(.naturalSize)
            let preferredTransform = try await vTrack.load(.preferredTransform)
            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideoTrack)
            layerInstruction.setTransform(
                aspectFillTransform(naturalSize: naturalSize, preferredTransform: preferredTransform, targetSize: canvasSize),
                at: cursor
            )

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: introDuration)
            instruction.layerInstructions = [layerInstruction]
            instructions.append(instruction)

            cursor = CMTimeAdd(cursor, introDuration)
            introDurationSeconds = introDuration.seconds
        }

        let mainAsset = AVURLAsset(url: recordedURL)
        let mainDuration = try await mainAsset.load(.duration)
        let mainVideoTracks = try await mainAsset.loadTracks(withMediaType: .video)
        let mainAudioTracks = try await mainAsset.loadTracks(withMediaType: .audio)

        if let vTrack = mainVideoTracks.first {
            let range = CMTimeRange(start: .zero, duration: mainDuration)
            try compVideoTrack.insertTimeRange(range, of: vTrack, at: cursor)
            if let aTrack = mainAudioTracks.first {
                try? compAudioTrack.insertTimeRange(range, of: aTrack, at: cursor)
            }

            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideoTrack)
            layerInstruction.setTransform(.identity, at: cursor)

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: mainDuration)
            instruction.layerInstructions = [layerInstruction]
            instructions.append(instruction)
        }

        if compAudioTrack.segments.isEmpty {
            composition.removeTrack(compAudioTrack)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = canvasSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 60)
        videoComposition.instructions = instructions

        let stitchedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stitched_\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: stitchedURL)

        guard let exporter = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw NSError(domain: "TechShortsStudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to stitch intro."])
        }
        exporter.outputURL = stitchedURL
        exporter.outputFileType = .mp4
        exporter.videoComposition = videoComposition
        await exporter.export()

        guard exporter.status == .completed else {
            throw exporter.error ?? NSError(domain: "TechShortsStudio", code: 3, userInfo: [NSLocalizedDescriptionKey: "Intro stitch failed."])
        }
        return (stitchedURL, introDurationSeconds)
    }

    func saveVideoToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "TechShortsStudio", code: 4, userInfo: [NSLocalizedDescriptionKey: "Photos Add permission denied."])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }

    @MainActor
    private func renderCaptionBanners(
        captions: [CaptionChunk],
        introOffset: TimeInterval
    ) -> [RenderedCaptionBanner] {
        let boxWidth: CGFloat = canvasSize.width - 140
        let horizontalPad: CGFloat = 28
        let verticalPad: CGFloat = 18

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping

        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 48, weight: .heavy),
            .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph
        ]

        return captions.compactMap { chunk in
            let text = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }

            let attributed = NSAttributedString(string: text.uppercased(), attributes: attrs)
            let textBounds = attributed.boundingRect(
                with: CGSize(width: boxWidth - horizontalPad * 2, height: 320),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
            let pillWidth = min(boxWidth, ceil(textBounds.width) + horizontalPad * 2)
            let pillHeight = max(84, ceil(textBounds.height) + verticalPad * 2)
            let pillSize = CGSize(width: pillWidth, height: pillHeight)

            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            format.opaque = false

            let renderer = UIGraphicsImageRenderer(size: pillSize, format: format)
            let uiImage = renderer.image { _ in
                let rect = CGRect(origin: .zero, size: pillSize).insetBy(dx: 2, dy: 2)
                let path = UIBezierPath(roundedRect: rect, cornerRadius: 20)
                UIColor.black.withAlphaComponent(0.80).setFill()
                path.fill()
                UIColor.systemCyan.withAlphaComponent(0.85).setStroke()
                path.lineWidth = 3
                path.stroke()

                let drawRect = CGRect(
                    x: horizontalPad,
                    y: (pillSize.height - ceil(textBounds.height)) / 2,
                    width: pillSize.width - horizontalPad * 2,
                    height: ceil(textBounds.height)
                )
                attributed.draw(in: drawRect)
            }

            guard let ci = CIImage(image: uiImage) else { return nil }
            // Center horizontally and position ~21% up from bottom (Shorts UI safe zone)
            let tx = (canvasSize.width - pillWidth) / 2
            let ty: CGFloat = 400
            let positioned = ci.transformed(by: CGAffineTransform(translationX: tx, y: ty))

            let start = max(0, chunk.startTime + introOffset)
            let end = max(start + 0.25, chunk.endTime + introOffset)
            return RenderedCaptionBanner(start: start, end: end, image: positioned)
        }
    }

    private func aspectFillTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        targetSize: CGSize
    ) -> CGAffineTransform {
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let width = abs(transformedRect.width)
        let height = abs(transformedRect.height)
        guard width > 0, height > 0 else { return .identity }

        let scale = max(targetSize.width / width, targetSize.height / height)
        let scaledW = width * scale
        let scaledH = height * scale
        let tx = (targetSize.width - scaledW) / 2 - transformedRect.origin.x * scale
        let ty = (targetSize.height - scaledH) / 2 - transformedRect.origin.y * scale

        return preferredTransform
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
    }
}
