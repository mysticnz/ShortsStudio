import Foundation
import Speech

final class SpeechCaptionEngine: ObservableObject {
    @Published var isTranscribing = false
    @Published var statusMessage: String?

    func transcribeRecordedVideo(at url: URL) async -> [CaptionChunk] {
        let authStatus = await requestSpeechAuthorization()
        guard authStatus == .authorized else {
            await MainActor.run {
                self.statusMessage = "Speech recognition permission not granted."
            }
            return []
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            await MainActor.run {
                self.statusMessage = "Speech recognizer is unavailable right now."
            }
            return []
        }

        await MainActor.run {
            self.isTranscribing = true
            self.statusMessage = "Generating on-device captions..."
        }
        defer {
            Task { @MainActor in
                self.isTranscribing = false
            }
        }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        return await withCheckedContinuation { continuation in
            var didResume = false
            recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    if !didResume {
                        didResume = true
                        Task { @MainActor in
                            self.statusMessage = "Transcription note: \(error.localizedDescription)"
                        }
                        continuation.resume(returning: [])
                    }
                    return
                }

                guard let result, result.isFinal else { return }
                let chunks = Self.groupSegmentsIntoChunks(result.bestTranscription.segments)
                if !didResume {
                    didResume = true
                    Task { @MainActor in
                        self.statusMessage = "Generated \(chunks.count) caption cues."
                    }
                    continuation.resume(returning: chunks)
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

    private static func groupSegmentsIntoChunks(_ segments: [SFTranscriptionSegment]) -> [CaptionChunk] {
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
                        startTime: first.timestamp,
                        endTime: last.timestamp + max(last.duration, 0.3)
                    ))
                }
                buffer.removeAll()
            }
        }

        if let first = buffer.first, let last = buffer.last {
            let text = buffer.map(\.substring).joined(separator: " ")
            chunks.append(CaptionChunk(
                text: text,
                startTime: first.timestamp,
                endTime: last.timestamp + max(last.duration, 0.3)
            ))
        }

        return chunks
    }
}
