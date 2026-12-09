import Foundation
import AVFoundation
import Speech

final class SpeechCaptionEngine: ObservableObject {
    @Published var isTranscribing = false
    @Published var statusMessage: String?

    private let speechLock = NSLock()
    private var recognizer: SFSpeechRecognizer?
    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?
    private var currentTask: SFSpeechRecognitionTask?

    private var takeStartDate: Date?
    private var segmentStartOffset: TimeInterval = 0
    private var segmentStartDate: Date?
    private var activeSegmentChunks: [CaptionChunk] = []
    private var committedChunks: [CaptionChunk] = []
    private var isLiveActive = false

    func requestPermissionIfNeeded() async {
        _ = await requestSpeechAuthorization()
    }

    func startLiveTranscription() {
        let authStatus = SFSpeechRecognizer.authorizationStatus()
        guard authStatus == .authorized else {
            DispatchQueue.main.async {
                self.statusMessage = "Speech recognition not authorized yet (will prompt on stop)."
            }
            return
        }

        let rec = Self.makeBestRecognizer()
        guard let rec, rec.isAvailable else {
            DispatchQueue.main.async {
                self.statusMessage = "Speech recognizer unavailable right now."
            }
            return
        }

        speechLock.lock()
        self.recognizer = rec
        self.takeStartDate = Date()
        self.committedChunks = []
        self.activeSegmentChunks = []
        self.isLiveActive = true
        self.startNewLiveSegmentLocked(offset: 0)
        speechLock.unlock()
    }

    func appendLiveAudio(_ sampleBuffer: CMSampleBuffer) {
        speechLock.lock()
        guard isLiveActive else {
            speechLock.unlock()
            return
        }
        currentRequest?.appendAudioSampleBuffer(sampleBuffer)

        // Rotate every 45s so Apple's speech task never hits the ~60s limit on 2.5-min Shorts
        if let segStart = segmentStartDate,
           let takeStart = takeStartDate,
           Date().timeIntervalSince(segStart) >= 45.0 {
            let newOffset = Date().timeIntervalSince(takeStart)
            commitActiveSegmentLocked()
            startNewLiveSegmentLocked(offset: newOffset)
        }
        speechLock.unlock()
    }

    func finishLiveTranscription() async -> [CaptionChunk] {
        speechLock.lock()
        let wasActive = isLiveActive
        isLiveActive = false
        let req = currentRequest
        speechLock.unlock()

        guard wasActive else { return [] }

        await MainActor.run {
            self.isTranscribing = true
            self.statusMessage = "Finalizing live transcript..."
        }

        req?.endAudio()
        try? await Task.sleep(nanoseconds: 550_000_000)

        speechLock.lock()
        commitActiveSegmentLocked()
        currentTask?.cancel()
        currentTask = nil
        currentRequest = nil
        let result = committedChunks
        speechLock.unlock()

        await MainActor.run {
            self.isTranscribing = false
            if !result.isEmpty {
                self.statusMessage = "Generated \(result.count) caption cues."
            }
        }
        return result
    }

    func transcribeRecordedVideo(at url: URL) async -> [CaptionChunk] {
        let authStatus = await requestSpeechAuthorization()
        guard authStatus == .authorized else {
            await MainActor.run {
                self.statusMessage = "Speech permission denied. Enable Speech Recognition in iPad Settings."
            }
            return []
        }

        guard let rec = Self.makeBestRecognizer(), rec.isAvailable else {
            await MainActor.run {
                self.statusMessage = "Speech recognizer is unavailable. Check Dictation in iPad Settings."
            }
            return []
        }

        await MainActor.run {
            self.isTranscribing = true
            self.statusMessage = "Transcribing audio track..."
        }
        defer {
            Task { @MainActor in
                self.isTranscribing = false
            }
        }

        // Try on-device first if supported; if offline pack isn't downloaded or fails, retry with server recognition
        if rec.supportsOnDeviceRecognition {
            let onDeviceResult = await runURLTranscription(url: url, recognizer: rec, forceOnDevice: true)
            if !onDeviceResult.chunks.isEmpty {
                await MainActor.run {
                    self.statusMessage = "Generated \(onDeviceResult.chunks.count) caption cues."
                }
                return onDeviceResult.chunks
            }
        }

        let fallbackResult = await runURLTranscription(url: url, recognizer: rec, forceOnDevice: false)
        await MainActor.run {
            if !fallbackResult.chunks.isEmpty {
                self.statusMessage = "Generated \(fallbackResult.chunks.count) caption cues."
            } else if let err = fallbackResult.errorMessage {
                self.statusMessage = "Transcription error: \(err)"
            } else {
                self.statusMessage = "No speech detected in audio track."
            }
        }
        return fallbackResult.chunks
    }

    private func startNewLiveSegmentLocked(offset: TimeInterval) {
        currentTask?.cancel()
        currentRequest?.endAudio()

        guard let rec = recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if #available(iOS 16.0, *) {
            req.addsPunctuation = true
        }
        if rec.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }

        segmentStartOffset = offset
        segmentStartDate = Date()
        activeSegmentChunks = []
        currentRequest = req

        currentTask = rec.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let chunks = Self.groupSegmentsIntoChunks(
                    result.bestTranscription.segments,
                    baseOffset: offset
                )
                self.speechLock.lock()
                if self.currentRequest === req && !chunks.isEmpty {
                    self.activeSegmentChunks = chunks
                }
                self.speechLock.unlock()
            } else if error != nil && req.requiresOnDeviceRecognition {
                // On-device model missing; URL fallback will transcribe cleanly on stop
            }
        }
    }

    private func commitActiveSegmentLocked() {
        if !activeSegmentChunks.isEmpty {
            committedChunks.append(contentsOf: activeSegmentChunks)
            activeSegmentChunks = []
        }
    }

    private func runURLTranscription(
        url: URL,
        recognizer: SFSpeechRecognizer,
        forceOnDevice: Bool
    ) async -> (chunks: [CaptionChunk], errorMessage: String?) {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true
        if #available(iOS 16.0, *) {
            request.addsPunctuation = true
        }
        request.requiresOnDeviceRecognition = forceOnDevice

        return await withCheckedContinuation { continuation in
            var didResume = false
            var latestChunks: [CaptionChunk] = []

            recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    let parsed = Self.groupSegmentsIntoChunks(result.bestTranscription.segments, baseOffset: 0)
                    if !parsed.isEmpty {
                        latestChunks = parsed
                    }
                    if result.isFinal && !didResume {
                        didResume = true
                        continuation.resume(returning: (latestChunks, nil))
                        return
                    }
                }

                if let error, !didResume {
                    didResume = true
                    continuation.resume(returning: (latestChunks, error.localizedDescription))
                }
            }
        }
    }

    private func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private static func makeBestRecognizer() -> SFSpeechRecognizer? {
        if let local = SFSpeechRecognizer(locale: Locale.current), local.isAvailable {
            return local
        }
        return SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    }

    private static func groupSegmentsIntoChunks(
        _ segments: [SFTranscriptionSegment],
        baseOffset: TimeInterval
    ) -> [CaptionChunk] {
        guard !segments.isEmpty else { return [] }
        var chunks: [CaptionChunk] = []
        var buffer: [SFTranscriptionSegment] = []

        for seg in segments {
            buffer.append(seg)
            let combinedLength = buffer.map(\.substring).joined(separator: " ").count
            let span = (seg.timestamp + seg.duration) - (buffer.first?.timestamp ?? seg.timestamp)

            if buffer.count >= 4 || combinedLength >= 24 || span >= 1.8 {
                if let first = buffer.first, let last = buffer.last {
                    let text = buffer.map(\.substring).joined(separator: " ")
                    chunks.append(CaptionChunk(
                        text: text,
                        startTime: baseOffset + first.timestamp,
                        endTime: baseOffset + last.timestamp + max(last.duration, 0.3)
                    ))
                }
                buffer.removeAll()
            }
        }

        if let first = buffer.first, let last = buffer.last {
            let text = buffer.map(\.substring).joined(separator: " ")
            chunks.append(CaptionChunk(
                text: text,
                startTime: baseOffset + first.timestamp,
                endTime: baseOffset + last.timestamp + max(last.duration, 0.3)
            ))
        }

        return chunks
    }
}
