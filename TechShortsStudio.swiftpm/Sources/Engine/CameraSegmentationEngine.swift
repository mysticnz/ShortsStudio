import Foundation
import AVFoundation
import Vision
import CoreImage
import UIKit

final class CameraSegmentationEngine: NSObject, ObservableObject {
    @Published var isSessionRunning = false
    @Published var activeFPS: Double = 0
    @Published var audioLevel: Float = 0
    @Published var activeMicName: String = "Checking mic..."
    @Published var cutoutEnabled: Bool = true
    @Published var temporalSmoothingEnabled: Bool = true
    @Published var segmentationQuality: SegmentationQualityOption = .balanced {
        didSet { updateQualityLevel() }
    }
    @Published var errorMessage: String?

    var onFrameOutput: ((_ cameraBuffer: CVPixelBuffer, _ maskBuffer: CVPixelBuffer?, _ presentationTime: CMTime) -> Void)?
    var onAudioOutput: ((_ sampleBuffer: CMSampleBuffer) -> Void)?

    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.techshorts.session")
    private let videoOutputQueue = DispatchQueue(label: "com.techshorts.video", qos: .userInteractive)
    private let audioOutputQueue = DispatchQueue(label: "com.techshorts.audio", qos: .userInteractive)

    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let sequenceHandler = VNSequenceRequestHandler()
    private let segmentationRequest = VNGeneratePersonSegmentationRequest()

    private var videoDevice: AVCaptureDevice?
    private var videoConnection: AVCaptureConnection?
    private var rotationCoordinator: Any?

    private var fpsFrameCounter = 0
    private var fpsLastTick = CFAbsoluteTimeGetCurrent()
    private var isConfigured = false
    private var smoothedMaskBuffer: CVPixelBuffer?

    override init() {
        super.init()
        segmentationRequest.qualityLevel = .balanced
        segmentationRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOrientationChange),
            name: UIDevice.orientationDidChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func requestPermissionsAndStart() {
        Task {
            let camGranted = await AVCaptureDevice.requestAccess(for: .video)
            let micGranted = await AVCaptureDevice.requestAccess(for: .audio)
            await MainActor.run {
                if !camGranted {
                    self.errorMessage = "Camera permission is required to film."
                    return
                }
                if !micGranted {
                    self.errorMessage = "Microphone permission is required to record audio."
                }
            }
            if camGranted {
                self.startSession()
            }
        }
    }

    func startSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureAudioSession()
            if !self.isConfigured {
                self.configureCaptureSession()
            }
            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
                DispatchQueue.main.async {
                    self.isSessionRunning = self.captureSession.isRunning
                }
            }
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self, self.captureSession.isRunning else { return }
            self.captureSession.stopRunning()
            DispatchQueue.main.async {
                self.isSessionRunning = false
            }
        }
    }

    private func updateQualityLevel() {
        switch segmentationQuality {
        case .fast:
            segmentationRequest.qualityLevel = .fast
        case .balanced:
            segmentationRequest.qualityLevel = .balanced
        case .accurate:
            segmentationRequest.qualityLevel = .accurate
        }
    }

    private func configureAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
            )
            try audioSession.setPreferredSampleRate(48_000)
            try audioSession.setActive(true)
            refreshMicName()
        } catch {
            DispatchQueue.main.async {
                self.errorMessage = "Audio setup failed: \(error.localizedDescription)"
            }
        }
    }

    @objc private func handleAudioRouteChange() {
        refreshMicName()
    }

    private func refreshMicName() {
        let route = AVAudioSession.sharedInstance().currentRoute
        let name = route.inputs.first?.portName ?? "No Mic Detected"
        DispatchQueue.main.async {
            self.activeMicName = name
        }
    }

    private func configureCaptureSession() {
        captureSession.beginConfiguration()
        captureSession.sessionPreset = .inputPriority

        // Prefer front camera on iPad Air (landscape center-edge camera)
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera],
            mediaType: .video,
            position: .front
        )
        guard let camera = discovery.devices.first ?? AVCaptureDevice.default(for: .video) else {
            captureSession.commitConfiguration()
            DispatchQueue.main.async {
                self.errorMessage = "No camera found on this iPad."
            }
            return
        }
        self.videoDevice = camera

        do {
            let videoInput = try AVCaptureDeviceInput(device: camera)
            if captureSession.canAddInput(videoInput) {
                captureSession.addInput(videoInput)
            }
            configureHighest60FPSFormat(for: camera)
        } catch {
            captureSession.commitConfiguration()
            DispatchQueue.main.async {
                self.errorMessage = "Camera input error: \(error.localizedDescription)"
            }
            return
        }

        if let mic = AVCaptureDevice.default(for: .audio),
           let audioInput = try? AVCaptureDeviceInput(device: mic),
           captureSession.canAddInput(audioInput) {
            captureSession.addInput(audioInput)
        }

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)
        if captureSession.canAddOutput(videoOutput) {
            captureSession.addOutput(videoOutput)
        }

        audioOutput.setSampleBufferDelegate(self, queue: audioOutputQueue)
        if captureSession.canAddOutput(audioOutput) {
            captureSession.addOutput(audioOutput)
        }

        if let connection = videoOutput.connection(with: .video) {
            self.videoConnection = connection
            if connection.isVideoMirroringSupported {
                connection.isVideoMirrored = (camera.position == .front)
            }
            applyVideoOrientation(connection: connection, device: camera)
        }

        captureSession.commitConfiguration()
        isConfigured = true
    }

    private func configureHighest60FPSFormat(for device: AVCaptureDevice) {
        // Pick the best format supporting >= 60fps (preferring 1080p over 4K to keep Vision fast)
        var bestFormat: AVCaptureDevice.Format?
        var bestScore = -1
        var bestMaxFPS: Double = 30

        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let maxFPS = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            guard maxFPS >= 30 else { continue }

            let supports60 = maxFPS >= 59.9
            let is1080p = dims.width == 1920 && dims.height == 1080
            let is720p = dims.width == 1280 && dims.height == 720
            var score = Int(dims.width)
            if supports60 { score += 100_000 }
            if is1080p { score += 50_000 }
            else if is720p { score += 25_000 }

            if score > bestScore {
                bestScore = score
                bestFormat = format
                bestMaxFPS = min(maxFPS, 60.0)
            }
        }

        guard let chosen = bestFormat else { return }
        do {
            try device.lockForConfiguration()
            device.activeFormat = chosen
            let frameDuration = CMTime(value: 1, timescale: CMTimeScale(bestMaxFPS.rounded()))
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
            device.unlockForConfiguration()
        } catch {
            // Fall back to default format if locked
        }
    }

    @objc private func handleOrientationChange() {
        sessionQueue.async { [weak self] in
            guard let self, let conn = self.videoConnection, let dev = self.videoDevice else { return }
            self.applyVideoOrientation(connection: conn, device: dev)
        }
    }

    private func applyVideoOrientation(connection: AVCaptureConnection, device: AVCaptureDevice) {
        if #available(iOS 17.0, *) {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            self.rotationCoordinator = coordinator
            let angle = coordinator.videoRotationAngleForHorizonLevelCapture
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        } else {
            DispatchQueue.main.async {
                let interfaceOrientation = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.interfaceOrientation ?? .landscapeRight
                let mapped: AVCaptureVideoOrientation
                switch interfaceOrientation {
                case .landscapeLeft: mapped = .landscapeLeft
                case .landscapeRight: mapped = .landscapeRight
                case .portraitUpsideDown: mapped = .portraitUpsideDown
                default: mapped = .portrait
                }
                if connection.isVideoOrientationSupported {
                    connection.videoOrientation = mapped
                }
            }
        }
    }
}

extension CameraSegmentationEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === audioOutput {
            updateAudioLevel(from: sampleBuffer)
            onAudioOutput?(sampleBuffer)
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        var maskBuffer: CVPixelBuffer?
        if cutoutEnabled {
            do {
                try sequenceHandler.perform([segmentationRequest], on: pixelBuffer)
                if let rawMask = segmentationRequest.results?.first?.pixelBuffer {
                    maskBuffer = temporalSmoothingEnabled ? smoothMaskTemporally(rawMask) : rawMask
                }
            } catch {
                maskBuffer = nil
            }
        } else {
            smoothedMaskBuffer = nil
        }

        onFrameOutput?(pixelBuffer, maskBuffer, pts)
        trackFPS()
    }

    private func smoothMaskTemporally(_ current: CVPixelBuffer) -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(current)
        let height = CVPixelBufferGetHeight(current)
        let pixelFormat = CVPixelBufferGetPixelFormatType(current)

        if smoothedMaskBuffer == nil
            || CVPixelBufferGetWidth(smoothedMaskBuffer!) != width
            || CVPixelBufferGetHeight(smoothedMaskBuffer!) != height {
            var newBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                pixelFormat,
                [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
                &newBuffer
            )
            guard status == kCVReturnSuccess, let created = newBuffer else { return current }
            copyPixelBuffer(from: current, to: created)
            smoothedMaskBuffer = created
            return created
        }

        guard let prev = smoothedMaskBuffer else { return current }
        CVPixelBufferLockBaseAddress(current, .readOnly)
        CVPixelBufferLockBaseAddress(prev, [])
        defer {
            CVPixelBufferUnlockBaseAddress(prev, [])
            CVPixelBufferUnlockBaseAddress(current, .readOnly)
        }

        guard let curBase = CVPixelBufferGetBaseAddress(current),
              let prevBase = CVPixelBufferGetBaseAddress(prev) else { return current }

        let curStride = CVPixelBufferGetBytesPerRow(current)
        let prevStride = CVPixelBufferGetBytesPerRow(prev)
        let curPtr = curBase.assumingMemoryBound(to: UInt8.self)
        let prevPtr = prevBase.assumingMemoryBound(to: UInt8.self)

        for y in 0..<height {
            let curRow = curPtr + y * curStride
            let prevRow = prevPtr + y * prevStride
            for x in 0..<width {
                // 75% current + 25% previous frame cuts hair/shoulder shimmer with minimal lag
                prevRow[x] = UInt8((Int(curRow[x]) * 3 + Int(prevRow[x])) >> 2)
            }
        }
        return prev
    }

    private func copyPixelBuffer(from src: CVPixelBuffer, to dst: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let sBase = CVPixelBufferGetBaseAddress(src),
              let dBase = CVPixelBufferGetBaseAddress(dst) else { return }
        let height = CVPixelBufferGetHeight(src)
        let sStride = CVPixelBufferGetBytesPerRow(src)
        let dStride = CVPixelBufferGetBytesPerRow(dst)
        let copyWidth = min(sStride, dStride)
        for y in 0..<height {
            memcpy(dBase + y * dStride, sBase + y * sStride, copyWidth)
        }
    }

    private func trackFPS() {
        fpsFrameCounter += 1
        let now = CFAbsoluteTimeGetCurrent()
        let delta = now - fpsLastTick
        if delta >= 0.5 {
            let fps = Double(fpsFrameCounter) / delta
            fpsFrameCounter = 0
            fpsLastTick = now
            DispatchQueue.main.async {
                self.activeFPS = fps
            }
        }
    }

    private func updateAudioLevel(from sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var length = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &length,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let ptr = dataPointer, length > 0 else { return }

        var rms: Float = 0
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0

        if isFloat && asbd.mBitsPerChannel == 32 {
            let count = length / MemoryLayout<Float>.size
            let samples = UnsafeRawPointer(ptr).bindMemory(to: Float.self, capacity: count)
            var sum: Float = 0
            for i in 0..<count {
                let s = samples[i]
                sum += s * s
            }
            rms = count > 0 ? sqrt(sum / Float(count)) : 0
        } else if asbd.mBitsPerChannel == 16 {
            let count = length / MemoryLayout<Int16>.size
            let samples = UnsafeRawPointer(ptr).bindMemory(to: Int16.self, capacity: count)
            var sum: Float = 0
            for i in 0..<count {
                let s = Float(samples[i]) / Float(Int16.max)
                sum += s * s
            }
            rms = count > 0 ? sqrt(sum / Float(count)) : 0
        }

        let db = 20 * log10(max(rms, 0.00001))
        let normalized = max(0, min(1, (db + 50) / 50))
        DispatchQueue.main.async {
            self.audioLevel = normalized
        }
    }
}
