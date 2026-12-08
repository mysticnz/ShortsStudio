import Foundation
import AVFoundation
import SwiftUI
import PhotosUI
import Combine
import UniformTypeIdentifiers

@MainActor
final class StudioViewModel: ObservableObject {
    @Published var topics: [TopicItem] = TopicItem.defaultFiveTopics()
    @Published var activeTopicIndex: Int = 0
    @Published var introClipURL: URL?
    @Published var introDurationSeconds: Double = 0

    @Published var globalLayout: LayoutMode = .floatingCutout {
        didSet { syncRenderState() }
    }
    @Published var cutoutScale: CGFloat = 0.45 {
        didSet { syncRenderState() }
    }
    @Published var cutoutPosition: CutoutPosition = .bottomRight {
        didSet { syncRenderState() }
    }

    @Published var elapsedSeconds: Double = 0
    @Published var topicElapsedSeconds: Double = 0
    @Published var isRecording: Bool = false

    @Published var showCaptionSheet: Bool = false
    @Published var showRemoteSheet: Bool = false
    @Published var recordedTakeURL: URL?
    @Published var captionChunks: [CaptionChunk] = []
    @Published var burnCaptionsOnExport: Bool = true
    @Published var exportedVideoURL: URL?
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
        var isRecording: Bool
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
            isRecording: false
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

    func toggleRecording() {
        if isRecording {
            Task { await stopRecording() }
        } else {
            startRecording()
        }
    }

    func startRecording() {
        guard !isRecording else { return }
        do {
            _ = try recorder.startRecording()
            isRecording = true
            recordingStartDate = Date()
            topicSwitchDate = Date()
            elapsedSeconds = introDurationSeconds
            topicElapsedSeconds = 0
            exportedVideoURL = nil
            syncRenderState()

            timerCancellable = Timer.publish(every: 0.1, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in
                    guard let self, let start = self.recordingStartDate else { return }
                    let now = Date()
                    self.elapsedSeconds = self.introDurationSeconds + now.timeIntervalSince(start)
                    self.topicElapsedSeconds = now.timeIntervalSince(self.topicSwitchDate)
                    self.syncRenderState()
                }
        } catch {
            alertMessage = "Could not start recording: \(error.localizedDescription)"
        }
    }

    func stopRecording() async {
        guard isRecording else { return }
        timerCancellable?.cancel()
        timerCancellable = nil
        isRecording = false
        syncRenderState()

        guard let recordedURL = await recorder.stopRecording() else {
            alertMessage = "Recording failed to finalize."
            return
        }

        recordedTakeURL = recordedURL
        captionChunks = []
        showCaptionSheet = true
        captionChunks = await speechEngine.transcribeRecordedVideo(at: recordedURL)
    }

    func exportFinalVideo() async {
        guard let recordedTakeURL else { return }
        do {
            let finalURL = try await recorder.exportFinalShort(
                introURL: introClipURL,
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
        let isSecurityScoped = url.startAccessingSecurityScopedResource()
        defer { if isSecurityScoped { url.stopAccessingSecurityScopedResource() } }

        do {
            let ext = url.pathExtension.lowercased()
            let dest = try copyFileToStudioFolder(sourceURL: url, prefix: "topic_\(index)")
            let videoExts = ["mp4", "mov", "m4v"]
            topics[index].mediaKind = videoExts.contains(ext) ? .video : .image
            topics[index].mediaURL = dest
            if index == activeTopicIndex {
                compositor.updateActiveTopic(topics[index])
                syncRenderState()
            }
        } catch {
            alertMessage = "File import error: \(error.localizedDescription)"
        }
    }

    func setIntroClip(from item: PhotosPickerItem) async {
        do {
            if let movie = try await item.loadTransferable(type: PickedMovieFile.self) {
                let saved = try copyFileToStudioFolder(sourceURL: movie.url, fixedName: "intro_clip.\(movie.url.pathExtension)")
                await applyIntroURL(saved)
            }
        } catch {
            alertMessage = "Could not load intro clip: \(error.localizedDescription)"
        }
    }

    func setIntroClip(fromFileURL url: URL) {
        let isSecurityScoped = url.startAccessingSecurityScopedResource()
        defer { if isSecurityScoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension
            let saved = try copyFileToStudioFolder(sourceURL: url, fixedName: "intro_clip.\(ext)")
            Task { await applyIntroURL(saved) }
        } catch {
            alertMessage = "Intro import error: \(error.localizedDescription)"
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
            currentTopicTitle: current.title,
            currentTopicCue: current.scriptCue,
            nextTopicTitle: topics[nextIdx].title,
            layoutMode: (current.layoutOverride ?? globalLayout).rawValue,
            micName: cameraEngine.activeMicName
        )

        stateLock.lock()
        snapshot = RenderSnapshot(
            topic: current,
            layout: globalLayout,
            cutoutScale: cutoutScale,
            cutoutPosition: cutoutPosition,
            isRecording: isRecording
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
                cutoutPosition: state.cutoutPosition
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
