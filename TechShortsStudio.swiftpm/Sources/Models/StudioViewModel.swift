import Foundation
import AVFoundation
import SwiftUI
import PhotosUI
import Combine
import UniformTypeIdentifiers
import UIKit

@MainActor
final class StudioViewModel: ObservableObject {
    @Published var topics: [TopicItem] = TopicItem.defaultFiveTopics()
    @Published var activeTopicIndex: Int = 0
    @Published var introClipURL: URL?
    @Published var introDurationSeconds: Double = 0
    @Published var introVoiceoverEnabled: Bool = true
    @Published var introScriptCue: String = "Here are today's top 5 tech stories!" {
        didSet { syncRenderState() }
    }
    @Published var isPlayingIntroInTake: Bool = false

    @Published var globalLayout: LayoutMode = .floatingCutout {
        didSet { syncRenderState() }
    }
    @Published var cutoutScale: CGFloat = 0.45 {
        didSet { syncRenderState() }
    }
    @Published var cutoutPosition: CutoutPosition = .bottomRight {
        didSet { syncRenderState() }
    }
    @Published var edgePolishEnabled: Bool = true {
        didSet { syncRenderState() }
    }
    @Published var edgeTighten: Float = 1.2 {
        didSet { syncRenderState() }
    }
    @Published var cutoutShadowEnabled: Bool = true {
        didSet { syncRenderState() }
    }

    @Published var elapsedSeconds: Double = 0
    @Published var topicElapsedSeconds: Double = 0
    @Published var isRecording: Bool = false

    @Published var showCaptionSheet: Bool = false
    @Published var showRemoteSheet: Bool = false
    @Published var showIntroPreviewSheet: Bool = false
    @Published var recordedTakeURL: URL?
    @Published var captionChunks: [CaptionChunk] = []
    @Published var burnCaptionsOnExport: Bool = true
    @Published var exportedVideoURL: URL?
    @Published var isImportingMedia: Bool = false
    @Published var alertMessage: String?

    let cameraEngine = CameraSegmentationEngine()
    let compositor = CompositorEngine()
    let recorder: VideoRecorderEngine
    let speechEngine = SpeechCaptionEngine()
    let remoteServer = PhoneRemoteServer()
    let previewTarget: PreviewRenderTarget

    let targetDurationSeconds: Double = 165 // 2:45 target (safe buffer under 3:00 Shorts limit)
    let maxDurationSeconds: Double = 180    // 3:00 hard cap

    private var timerCancellable: AnyCancellable?
    private var recordingStartDate: Date?
    private var topicSwitchDate: Date = Date()
    private let introBookmarkKey = "savedIntroFilename"

    // Thread-safe render state snapshot read at 60fps on video queue
    private struct RenderSnapshot {
        var topic: TopicItem
        var layout: LayoutMode
        var cutoutScale: CGFloat
        var cutoutPosition: CutoutPosition
        var edgePolishEnabled: Bool
        var edgeTighten: Float
        var cutoutShadowEnabled: Bool
        var isRecording: Bool
        var isPlayingIntro: Bool
    }
    private let stateLock = NSLock()
    private var snapshot: RenderSnapshot
    private var remoteSnapshot: RemoteStatePayload

    init() {
        self.recorder = VideoRecorderEngine(ciContext: compositor.ciContext)
        self.previewTarget = PreviewRenderTarget(
            ciContext: compositor.ciContext,
            mtlDevice: compositor.mtlDevice
        )
        let initialTopics = TopicItem.defaultFiveTopics()
        self.snapshot = RenderSnapshot(
            topic: initialTopics[0],
            layout: .floatingCutout,
            cutoutScale: 0.45,
            cutoutPosition: .bottomRight,
            edgePolishEnabled: true,
            edgeTighten: 1.2,
            cutoutShadowEnabled: true,
            isRecording: false,
            isPlayingIntro: false
        )
        self.remoteSnapshot = RemoteStatePayload(
            isRecording: false,
            elapsedSeconds: 0,
            targetSeconds: 165,
            maxSeconds: 180,
            activeTopicIndex: 0,
            totalTopics: initialTopics.count,
            currentTopicTitle: initialTopics[0].title,
            currentTopicCue: initialTopics[0].scriptCue,
            nextTopicTitle: initialTopics[1].title,
            layoutMode: LayoutMode.floatingCutout.rawValue,
            micName: "Checking mic..."
        )

        loadSavedIntro()
        wireCallbacks()
    }

    func startStudio() {
        cameraEngine.requestPermissionsAndStart()
        Task { await speechEngine.requestPermissionIfNeeded() }
        compositor.updateActiveTopic(topics[activeTopicIndex])
        remoteServer.start()
    }

    func stopStudio() {
        cameraEngine.stopSession()
        remoteServer.stop()
    }

    var currentTopic: TopicItem {
        topics[activeTopicIndex]
    }

    func selectTopic(at index: Int) {
        guard topics.indices.contains(index) else { return }
        activeTopicIndex = index
        topicSwitchDate = Date()
        topicElapsedSeconds = 0
        compositor.updateActiveTopic(topics[index])
        syncRenderState()
    }

    func nextTopic() {
        let next = (activeTopicIndex + 1) % topics.count
        selectTopic(at: next)
    }

    func previousTopic() {
        let prev = (activeTopicIndex - 1 + topics.count) % topics.count
        selectTopic(at: prev)
    }

    func toggleLayout() {
        globalLayout = (globalLayout == .floatingCutout) ? .split6040 : .floatingCutout
    }

    func updateActiveMediaTransform(scale: CGFloat? = nil, offsetX: CGFloat? = nil, offsetY: CGFloat? = nil) {
        guard topics.indices.contains(activeTopicIndex) else { return }
        if let scale {
            topics[activeTopicIndex].mediaScale = min(3.5, max(0.25, scale))
        }
        if let offsetX {
            topics[activeTopicIndex].mediaOffsetX = min(900, max(-900, offsetX))
        }
        if let offsetY {
            topics[activeTopicIndex].mediaOffsetY = min(1400, max(-1400, offsetY))
        }
        syncRenderState()
    }

    func resetActiveMediaTransform() {
        guard topics.indices.contains(activeTopicIndex) else { return }
        topics[activeTopicIndex].mediaScale = 1.0
        topics[activeTopicIndex].mediaOffsetX = 0
        topics[activeTopicIndex].mediaOffsetY = 0
        syncRenderState()
    }

    func toggleRecording() {
        if isRecording {
            Task { await stopRecording() }
        } else {
            startRecording()
        }
    }

    func startRecording() {
        guard !isRecording else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        do {
            _ = try recorder.startRecording()
            let shouldPlayIntroLive = (introClipURL != nil && introVoiceoverEnabled)
            isRecording = true
            isPlayingIntroInTake = shouldPlayIntroLive
            recordingStartDate = Date()
            topicSwitchDate = Date()
            elapsedSeconds = shouldPlayIntroLive ? 0 : introDurationSeconds
            topicElapsedSeconds = 0
            exportedVideoURL = nil
            speechEngine.startLiveTranscription()
            syncRenderState()

            if shouldPlayIntroLive, let introURL = introClipURL {
                compositor.startIntroPlayback(url: introURL) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.finishIntroPhase()
                    }
                }
            }

            timerCancellable = Timer.publish(every: 0.1, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in
                    guard let self, let start = self.recordingStartDate else { return }
                    let now = Date()
                    let countIntroInClock = !(self.introClipURL != nil && self.introVoiceoverEnabled)
                    let baseOffset = countIntroInClock ? self.introDurationSeconds : 0
                    self.elapsedSeconds = baseOffset + now.timeIntervalSince(start)
                    self.topicElapsedSeconds = now.timeIntervalSince(self.topicSwitchDate)
                    self.syncRenderState()
                }
        } catch {
            alertMessage = "Could not start recording: \(error.localizedDescription)"
        }
    }

    private func finishIntroPhase() {
        guard isPlayingIntroInTake else { return }
        isPlayingIntroInTake = false
        topicSwitchDate = Date()
        topicElapsedSeconds = 0
        selectTopic(at: 0)
    }

    func stopRecording() async {
        guard isRecording else { return }
        timerCancellable?.cancel()
        timerCancellable = nil
        isPlayingIntroInTake = false
        compositor.stopIntroPlayback()
        isRecording = false
        syncRenderState()

        guard let recordedURL = await recorder.stopRecording() else {
            alertMessage = "Recording failed to finalize."
            return
        }

        recordedTakeURL = recordedURL
        captionChunks = []
        showCaptionSheet = true

        let liveChunks = await speechEngine.finishLiveTranscription()
        let hasValidTimestamps = liveChunks.contains { $0.endTime > 0.5 }
        if !liveChunks.isEmpty && hasValidTimestamps {
            captionChunks = liveChunks
        } else {
            captionChunks = await speechEngine.transcribeRecordedVideo(at: recordedURL)
        }
    }

    func retranscribeLastTake() async {
        guard let recordedTakeURL else { return }
        captionChunks = await speechEngine.transcribeRecordedVideo(at: recordedTakeURL)
    }

    func exportFinalVideo() async {
        guard let recordedTakeURL else { return }
        do {
            let introToPrepend = introVoiceoverEnabled ? nil : introClipURL
            let finalURL = try await recorder.exportFinalShort(
                introURL: introToPrepend,
                recordedURL: recordedTakeURL,
                captions: captionChunks,
                burnCaptions: burnCaptionsOnExport
            )
            exportedVideoURL = finalURL
        } catch {
            alertMessage = "Export error: \(error.localizedDescription)"
        }
    }

    func saveExportedToPhotos() async {
        guard let exportedVideoURL else { return }
        do {
            try await recorder.saveVideoToPhotos(exportedVideoURL)
            alertMessage = "Saved 60fps Short to Photos!"
        } catch {
            alertMessage = "Save to Photos failed: \(error.localizedDescription)"
        }
    }

    func attachPickedPhotoOrVideo(item: PhotosPickerItem, forTopicIndex index: Int) async {
        guard topics.indices.contains(index) else { return }
        do {
            if let movie = try await item.loadTransferable(type: PickedMovieFile.self) {
                topics[index].mediaKind = .video
                topics[index].mediaURL = movie.url
            } else if let data = try await item.loadTransferable(type: Data.self) {
                let dest = try saveDataToStudioFolder(data: data, ext: "jpg", prefix: "topic_\(index)")
                topics[index].mediaKind = .image
                topics[index].mediaURL = dest
            }
            if index == activeTopicIndex {
                compositor.updateActiveTopic(topics[index])
                syncRenderState()
            }
        } catch {
            alertMessage = "Could not load media: \(error.localizedDescription)"
        }
    }

    func attachMediaFromFileURL(_ url: URL, forTopicIndex index: Int) {
        guard topics.indices.contains(index) else { return }
        isImportingMedia = true

        Task {
            do {
                let (dest, mediaKind) = try await importCoordinatedMedia(from: url, prefix: "topic_\(index)", fixedName: nil)
                topics[index].mediaKind = mediaKind
                topics[index].mediaURL = dest
                if index == activeTopicIndex {
                    compositor.updateActiveTopic(topics[index])
                    syncRenderState()
                }
            } catch {
                alertMessage = "File import error: \(error.localizedDescription)"
            }
            isImportingMedia = false
        }
    }

    func setIntroClip(from item: PhotosPickerItem) async {
        do {
            if let movie = try await item.loadTransferable(type: PickedMovieFile.self) {
                let ext = movie.url.pathExtension.isEmpty ? "mp4" : movie.url.pathExtension
                let saved = try copyFileToStudioFolder(sourceURL: movie.url, fixedName: "intro_clip.\(ext)")
                await applyIntroURL(saved)
            }
        } catch {
            alertMessage = "Could not load intro clip: \(error.localizedDescription)"
        }
    }

    func setIntroClip(fromFileURL url: URL) {
        isImportingMedia = true
        Task {
            do {
                let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension
                let (saved, _) = try await importCoordinatedMedia(from: url, prefix: "intro", fixedName: "intro_clip.\(ext)")
                await applyIntroURL(saved)
            } catch {
                alertMessage = "Intro import error: \(error.localizedDescription)"
            }
            isImportingMedia = false
        }
    }

    func importCueText(fromFileURL url: URL, forTopicIndex index: Int) {
        guard topics.indices.contains(index) else { return }
        Task {
            do {
                let text = try await extractTextFromCoordinatedFile(url)
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else {
                    alertMessage = "That text document appears to be empty."
                    return
                }
                topics[index].scriptCue = cleaned
                if index == activeTopicIndex {
                    syncRenderState()
                }
            } catch {
                alertMessage = "Could not read text document: \(error.localizedDescription)"
            }
        }
    }

    func importBatchCues(fromFileURL url: URL) {
        Task {
            do {
                let raw = try await extractTextFromCoordinatedFile(url)
                let sections = Self.splitScriptIntoTopicSections(raw, maxCount: topics.count)
                guard !sections.isEmpty else {
                    alertMessage = "Could not find any text sections in that document."
                    return
                }
                for (i, section) in sections.enumerated() where topics.indices.contains(i) {
                    if let title = section.title, !title.isEmpty {
                        topics[i].title = title
                    }
                    topics[i].scriptCue = section.cue
                }
                syncRenderState()
            } catch {
                alertMessage = "Could not import script file: \(error.localizedDescription)"
            }
        }
    }

    func clearIntroClip() {
        introClipURL = nil
        introDurationSeconds = 0
        UserDefaults.standard.removeObject(forKey: introBookmarkKey)
    }

    private func applyIntroURL(_ url: URL) async {
        let asset = AVURLAsset(url: url)
        let dur = (try? await asset.load(.duration).seconds) ?? 0
        introClipURL = url
        introDurationSeconds = dur
        compositor.preloadIntroPoster(url: url)
        UserDefaults.standard.set(url.lastPathComponent, forKey: introBookmarkKey)
    }

    private func loadSavedIntro() {
        guard let filename = UserDefaults.standard.string(forKey: introBookmarkKey) else { return }
        let url = studioMediaDirectory().appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: url.path) {
            Task { await applyIntroURL(url) }
        }
    }

    private func syncRenderState() {
        let current = topics[activeTopicIndex]
        let nextIdx = (activeTopicIndex + 1) % topics.count
        let payload = RemoteStatePayload(
            isRecording: isRecording,
            elapsedSeconds: elapsedSeconds,
            targetSeconds: targetDurationSeconds,
            maxSeconds: maxDurationSeconds,
            activeTopicIndex: activeTopicIndex,
            totalTopics: topics.count,
            currentTopicTitle: isPlayingIntroInTake ? "00. Intro Voiceover" : current.title,
            currentTopicCue: isPlayingIntroInTake ? introScriptCue : current.scriptCue,
            nextTopicTitle: isPlayingIntroInTake ? current.title : topics[nextIdx].title,
            layoutMode: (current.layoutOverride ?? globalLayout).rawValue,
            micName: cameraEngine.activeMicName
        )

        stateLock.lock()
        snapshot = RenderSnapshot(
            topic: current,
            layout: globalLayout,
            cutoutScale: cutoutScale,
            cutoutPosition: cutoutPosition,
            edgePolishEnabled: edgePolishEnabled,
            edgeTighten: edgeTighten,
            cutoutShadowEnabled: cutoutShadowEnabled,
            isRecording: isRecording,
            isPlayingIntro: isPlayingIntroInTake
        )
        remoteSnapshot = payload
        stateLock.unlock()
    }

    private func wireCallbacks() {
        cameraEngine.onFrameOutput = { [weak self] cameraBuffer, maskBuffer, pts in
            guard let self else { return }
            self.stateLock.lock()
            let state = self.snapshot
            self.stateLock.unlock()

            let composed = self.compositor.composeFrame(
                cameraPixelBuffer: cameraBuffer,
                maskPixelBuffer: maskBuffer,
                topic: state.topic,
                globalLayout: state.layout,
                cutoutScale: state.cutoutScale,
                cutoutPosition: state.cutoutPosition,
                edgePolishEnabled: state.edgePolishEnabled,
                edgeTighten: state.edgeTighten,
                cutoutShadowEnabled: state.cutoutShadowEnabled,
                isPlayingIntro: state.isPlayingIntro
            )

            self.previewTarget.updateFrame(composed)
            if state.isRecording {
                self.recorder.appendVideoFrame(composed, at: pts)
            }
        }

        cameraEngine.onAudioOutput = { [weak self] sampleBuffer in
            guard let self else { return }
            self.stateLock.lock()
            let recording = self.snapshot.isRecording
            self.stateLock.unlock()
            if recording {
                self.recorder.appendAudioSample(sampleBuffer)
                self.speechEngine.appendLiveAudio(sampleBuffer)
            }
        }

        remoteServer.stateProvider = { [weak self] in
            guard let self else {
                return RemoteStatePayload(
                    isRecording: false, elapsedSeconds: 0, targetSeconds: 165, maxSeconds: 180,
                    activeTopicIndex: 0, totalTopics: 5, currentTopicTitle: "", currentTopicCue: "",
                    nextTopicTitle: "", layoutMode: "Floating", micName: ""
                )
            }
            self.stateLock.lock()
            let payload = self.remoteSnapshot
            self.stateLock.unlock()
            return payload
        }

        remoteServer.onCommand = { [weak self] action in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch action {
                case "next": self.nextTopic()
                case "prev": self.previousTopic()
                case "layout": self.toggleLayout()
                case "toggleRecord": self.toggleRecording()
                default: break
                }
            }
        }
    }

    private func studioMediaDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("TechShortsMedia", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func saveDataToStudioFolder(data: Data, ext: String, prefix: String) throws -> URL {
        let dest = studioMediaDirectory().appendingPathComponent("\(prefix)_\(UUID().uuidString).\(ext)")
        try data.write(to: dest)
        return dest
    }

    private func copyFileToStudioFolder(sourceURL: URL, prefix: String = "", fixedName: String? = nil) throws -> URL {
        let ext = sourceURL.pathExtension.isEmpty ? "mov" : sourceURL.pathExtension
        let name = fixedName ?? "\(prefix)_\(UUID().uuidString).\(ext)"
        let dest = studioMediaDirectory().appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: sourceURL, to: dest)
        return dest
    }

    private func importCoordinatedMedia(
        from sourceURL: URL,
        prefix: String,
        fixedName: String?
    ) async throws -> (URL, MediaKind) {
        let destDir = studioMediaDirectory()
        return try await Task.detached(priority: .userInitiated) {
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

            var coordError: NSError?
            var result: Result<(URL, MediaKind), Error>?

            let coordinator = NSFileCoordinator()
            coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { readableURL in
                do {
                    let resourceType = try? readableURL.resourceValues(forKeys: [.contentTypeKey]).contentType
                    let rawExt = readableURL.pathExtension
                    let lowerExt = rawExt.lowercased()
                    let utType = resourceType ?? UTType(filenameExtension: lowerExt)
                    let isVideo = utType?.conforms(to: .movie) == true
                        || utType?.conforms(to: .video) == true
                        || ["mp4", "mov", "m4v", "avi"].contains(lowerExt)
                    let ext = rawExt.isEmpty ? (isVideo ? "mp4" : "jpg") : rawExt

                    let name = fixedName ?? "\(prefix)_\(UUID().uuidString).\(ext)"
                    let dest = destDir.appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    try FileManager.default.copyItem(at: readableURL, to: dest)
                    result = .success((dest, isVideo ? .video : .image))
                } catch {
                    result = .failure(error)
                }
            }

            if let coordError { throw coordError }
            guard let result else {
                throw NSError(domain: "TechShortsStudio", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to access file from provider."])
            }
            return try result.get()
        }.value
    }

    private func extractTextFromCoordinatedFile(_ sourceURL: URL) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

            var coordError: NSError?
            var result: Result<String, Error>?

            let coordinator = NSFileCoordinator()
            coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { readableURL in
                do {
                    let ext = readableURL.pathExtension.lowercased()
                    if ["rtf", "rtfd", "html", "htm"].contains(ext) {
                        let attr = try NSAttributedString(url: readableURL, options: [:], documentAttributes: nil)
                        result = .success(attr.string)
                    } else if let utf8 = try? String(contentsOf: readableURL, encoding: .utf8) {
                        result = .success(utf8)
                    } else if let utf16 = try? String(contentsOf: readableURL, encoding: .utf16) {
                        result = .success(utf16)
                    } else {
                        let latin = try String(contentsOf: readableURL, encoding: .isoLatin1)
                        result = .success(latin)
                    }
                } catch {
                    result = .failure(error)
                }
            }

            if let coordError { throw coordError }
            guard let result else {
                throw NSError(domain: "TechShortsStudio", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to read text document."])
            }
            return try result.get()
        }.value
    }

    private static func splitScriptIntoTopicSections(_ raw: String, maxCount: Int) -> [(title: String?, cue: String)] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }

        let chunks: [String]
        if normalized.contains("\n---\n") || normalized.contains("\n---") {
            chunks = normalized.components(separatedBy: "---")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        } else {
            chunks = normalized.components(separatedBy: "\n\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        return Array(chunks.prefix(maxCount)).map { block in
            let lines = block.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if lines.count >= 2, lines[0].count <= 48 {
                let rawTitle = lines[0]
                    .replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let body = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return (rawTitle.isEmpty ? nil : rawTitle, body.isEmpty ? block : body)
            }
            return (nil, block)
        }
    }
}

struct PickedMovieFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).\(received.file.pathExtension)")
            if FileManager.default.fileExists(atPath: copy.path) {
                try? FileManager.default.removeItem(at: copy)
            }
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}
