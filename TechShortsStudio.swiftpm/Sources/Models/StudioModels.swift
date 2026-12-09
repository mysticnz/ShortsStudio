import Foundation
import CoreGraphics

enum LayoutMode: String, CaseIterable, Identifiable, Codable, Hashable {
    case floatingCutout = "Floating Cutout"
    case split6040 = "60/40 Split"

    var id: String { rawValue }
}

enum CutoutPosition: String, CaseIterable, Identifiable, Codable, Hashable {
    case bottomRight = "Right"
    case bottomCenter = "Center"
    case bottomLeft = "Left"

    var id: String { rawValue }
}

enum SegmentationQualityOption: String, CaseIterable, Identifiable, Codable, Hashable {
    case fast = "Fast (60fps+)"
    case balanced = "Balanced (60fps)"
    case accurate = "Accurate (High Detail)"

    var id: String { rawValue }
}

enum MediaKind: String, Codable {
    case none
    case image
    case video
}

struct TopicItem: Identifiable, Equatable {
    let id: UUID
    var title: String
    var scriptCue: String
    var mediaKind: MediaKind
    var mediaURL: URL?
    var mediaScale: CGFloat
    var mediaOffsetX: CGFloat
    var mediaOffsetY: CGFloat
    var layoutOverride: LayoutMode?
    var kenBurnsEnabled: Bool
    var targetSeconds: Int

    init(
        id: UUID = UUID(),
        title: String,
        scriptCue: String = "",
        mediaKind: MediaKind = .none,
        mediaURL: URL? = nil,
        mediaScale: CGFloat = 1.0,
        mediaOffsetX: CGFloat = 0,
        mediaOffsetY: CGFloat = 0,
        layoutOverride: LayoutMode? = nil,
        kenBurnsEnabled: Bool = true,
        targetSeconds: Int = 30
    ) {
        self.id = id
        self.title = title
        self.scriptCue = scriptCue
        self.mediaKind = mediaKind
        self.mediaURL = mediaURL
        self.mediaScale = mediaScale
        self.mediaOffsetX = mediaOffsetX
        self.mediaOffsetY = mediaOffsetY
        self.layoutOverride = layoutOverride
        self.kenBurnsEnabled = kenBurnsEnabled
        self.targetSeconds = targetSeconds
    }

    static func defaultFiveTopics() -> [TopicItem] {
        [
            TopicItem(title: "Topic 1", scriptCue: "Hook + headline summary for story #1"),
            TopicItem(title: "Topic 2", scriptCue: "Key specs or announcement for story #2"),
            TopicItem(title: "Topic 3", scriptCue: "Why this matters for story #3"),
            TopicItem(title: "Topic 4", scriptCue: "Release date / pricing for story #4"),
            TopicItem(title: "Topic 5", scriptCue: "Wrap-up + CTA for story #5")
        ]
    }
}

struct CaptionChunk: Identifiable, Equatable {
    let id: UUID
    var text: String
    var startTime: TimeInterval
    var endTime: TimeInterval

    init(
        id: UUID = UUID(),
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval
    ) {
        self.id = id
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
    }
}

struct RemoteStatePayload: Codable {
    let isRecording: Bool
    let elapsedSeconds: Double
    let targetSeconds: Double
    let maxSeconds: Double
    let activeTopicIndex: Int
    let totalTopics: Int
    let currentTopicTitle: String
    let currentTopicCue: String
    let nextTopicTitle: String
    let layoutMode: String
    let micName: String
}

struct RemoteCommandPayload: Codable {
    let action: String
}
