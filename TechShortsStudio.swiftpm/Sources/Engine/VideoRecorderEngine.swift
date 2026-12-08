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

        // 1. Optional Intro Clip prepended cleanly at 1080x1920
        if let introURL {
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
                let fillTransform = aspectFillTransform(
                    naturalSize: naturalSize,
                    preferredTransform: preferredTransform,
                    targetSize: canvasSize
                )
                layerInstruction.setTransform(fillTransform, at: cursor)

                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = CMTimeRange(start: cursor, duration: introDuration)
                instruction.layerInstructions = [layerInstruction]
                instructions.append(instruction)

                cursor = CMTimeAdd(cursor, introDuration)
                introDurationSeconds = introDuration.seconds
            }
        }

        // 2. Main Recorded Take (already 1080x1920 @ 60fps)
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

        if compAudioTrack.segments?.isEmpty ?? true {
            composition.removeTrack(compAudioTrack)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = canvasSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 60)
        videoComposition.instructions = instructions

        // 3. Burned-in Shorts-safe Captions
        if burnCaptions && !captions.isEmpty {
            let parentLayer = CALayer()
            let videoLayer = CALayer()
            parentLayer.frame = CGRect(origin: .zero, size: canvasSize)
            videoLayer.frame = CGRect(origin: .zero, size: canvasSize)
            parentLayer.addSublayer(videoLayer)

            let overlayLayer = buildCaptionOverlayLayer(
                captions: captions,
                introOffset: introDurationSeconds
            )
            parentLayer.addSublayer(overlayLayer)

            videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
                postProcessingAsVideoLayer: videoLayer,
                in: parentLayer
            )
        }

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("TechShort_\(Int(Date().timeIntervalSince1970)).mp4")
        if FileManager.default.fileExists(atPath: outURL.path) {
            try? FileManager.default.removeItem(at: outURL)
        }

        guard let exporter = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw NSError(domain: "TechShortsStudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize exporter."])
        }

        exporter.outputURL = outURL
        exporter.outputFileType = .mp4
        exporter.videoComposition = videoComposition
        exporter.shouldOptimizeForNetworkUse = true

        let progressTask = Task {
            while !Task.isCancelled && exporter.status == .exporting {
                await MainActor.run {
                    self.exportProgress = Double(exporter.progress)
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

    func saveVideoToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "TechShortsStudio", code: 4, userInfo: [NSLocalizedDescriptionKey: "Photos Add permission denied."])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }

    private func buildCaptionOverlayLayer(
        captions: [CaptionChunk],
        introOffset: TimeInterval
    ) -> CALayer {
        let container = CALayer()
        container.frame = CGRect(origin: .zero, size: canvasSize)

        for chunk in captions {
            let text = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let boxLayer = CALayer()
            boxLayer.backgroundColor = UIColor.black.withAlphaComponent(0.78).cgColor
            boxLayer.cornerRadius = 18
            boxLayer.borderWidth = 2
            boxLayer.borderColor = UIColor.systemCyan.withAlphaComponent(0.75).cgColor
            // Positioned ~22% up from bottom so YouTube Shorts UI chrome doesn't overlap
            boxLayer.frame = CGRect(x: 90, y: 400, width: canvasSize.width - 180, height: 126)
            boxLayer.opacity = 0

            let textLayer = CATextLayer()
            textLayer.string = text.uppercased()
            textLayer.font = UIFont.systemFont(ofSize: 48, weight: .heavy)
            textLayer.fontSize = 48
            textLayer.foregroundColor = UIColor.white.cgColor
            textLayer.alignmentMode = .center
            textLayer.isWrapped = true
            textLayer.contentsScale = 2.0
            textLayer.frame = CGRect(x: 20, y: 14, width: boxLayer.bounds.width - 40, height: 98)
            boxLayer.addSublayer(textLayer)

            let start = max(0, chunk.startTime + introOffset)
            let duration = max(0.25, chunk.endTime - chunk.startTime)

            let anim = CAKeyframeAnimation(keyPath: "opacity")
            anim.values = [0.0, 1.0, 1.0, 0.0]
            anim.keyTimes = [0.0, 0.05, 0.95, 1.0]
            anim.beginTime = AVCoreAnimationBeginTimeAtZero + start
            anim.duration = duration
            anim.isRemovedOnCompletion = false
            anim.fillMode = .both
            boxLayer.add(anim, forKey: "captionFade")

            container.addSublayer(boxLayer)
        }

        return container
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
