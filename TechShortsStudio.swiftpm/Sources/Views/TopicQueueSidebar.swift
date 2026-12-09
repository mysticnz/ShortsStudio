import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct TopicQueueSidebar: View {
    @ObservedObject var viewModel: StudioViewModel

    @State private var introPickerItem: PhotosPickerItem?
    @State private var topicPickerItems: [UUID: PhotosPickerItem] = [:]

    @State private var showIntroFileImporter = false
    @State private var showTopicFileImporter = false
    @State private var pendingTopicMediaIndex: Int?

    @State private var showBatchCueImporter = false
    @State private var editingTopicIndex: Int?

    private static let mediaFileTypes: [UTType] = [
        .image, .movie, .video, .audiovisualContent, .png, .jpeg, .heic, .gif, .webP, .mpeg4Movie, .quickTimeMovie
    ]

    private static let videoFileTypes: [UTType] = [
        .movie, .video, .audiovisualContent, .mpeg4Movie, .quickTimeMovie
    ]

    private static let textFileTypes: [UTType] = {
        var types: [UTType] = [.plainText, .text, .utf8PlainText, .rtf, .html]
        if let md = UTType(filenameExtension: "md") {
            types.append(md)
        }
        return types
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header + Batch Cue Import from OneDrive / Files
            HStack {
                Text("TODAY'S BATCH")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showBatchCueImporter = true
                } label: {
                    Label("Load Script", systemImage: "doc.text")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.cyan.opacity(0.18))
                        .foregroundStyle(.cyan)
                        .clipShape(Capsule())
                }
                .fileImporter(
                    isPresented: $showBatchCueImporter,
                    allowedContentTypes: Self.textFileTypes
                ) { result in
                    if case .success(let url) = result {
                        viewModel.importBatchCues(fromFileURL: url)
                    }
                }
            }

            if viewModel.isImportingMedia {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.8)
                    Text("Downloading from Files / OneDrive...")
                        .font(.caption)
                        .foregroundStyle(.cyan)
                }
                .padding(.horizontal, 8)
            }

            // Saved Intro Clip Card
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("00. Intro Clip", systemImage: "film.stack")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if viewModel.introClipURL != nil {
                        Text(String(format: "%.1fs", viewModel.introDurationSeconds))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.cyan)
                    } else {
                        Text("Optional")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    PhotosPicker(selection: $introPickerItem, matching: .videos) {
                        Label("Photos", systemImage: "photo.on.rectangle")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    Button {
                        showIntroFileImporter = true
                    } label: {
                        Label("Files", systemImage: "folder")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    if viewModel.introClipURL != nil {
                        Button {
                            viewModel.showIntroPreviewSheet = true
                        } label: {
                            Label("Play", systemImage: "play.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(Color.cyan.opacity(0.22))
                                .foregroundStyle(.cyan)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }

                        Button(role: .destructive) {
                            viewModel.clearIntroClip()
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .padding(6)
                        }
                    }
                }

                if viewModel.introClipURL != nil {
                    Toggle("Record Voiceover on Intro", isOn: $viewModel.introVoiceoverEnabled)
                        .font(.caption.weight(.medium))
                        .tint(.cyan)

                    if viewModel.introVoiceoverEnabled {
                        TextField("Intro voiceover cue...", text: $viewModel.introScriptCue)
                            .font(.caption)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
            .padding(10)
            .background(Color(uiColor: .secondarySystemBackground).opacity(0.75))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .onChange(of: introPickerItem) { newItem in
                guard let newItem else { return }
                Task { await viewModel.setIntroClip(from: newItem) }
            }
            .fileImporter(
                isPresented: $showIntroFileImporter,
                allowedContentTypes: Self.videoFileTypes
            ) { result in
                if case .success(let url) = result {
                    viewModel.setIntroClip(fromFileURL: url)
                }
            }

            // 5 Tech News Topics
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(Array(viewModel.topics.enumerated()), id: \.element.id) { idx, topic in
                        TopicRowCard(
                            index: idx,
                            topic: topic,
                            isActive: idx == viewModel.activeTopicIndex,
                            pickerSelection: Binding(
                                get: { topicPickerItems[topic.id] },
                                set: { newVal in
                                    topicPickerItems[topic.id] = newVal
                                    if let newVal {
                                        Task { await viewModel.attachPickedPhotoOrVideo(item: newVal, forTopicIndex: idx) }
                                    }
                                }
                            ),
                            onSelect: { viewModel.selectTopic(at: idx) },
                            onEditNotes: { editingTopicIndex = idx },
                            onOpenFiles: {
                                pendingTopicMediaIndex = idx
                                showTopicFileImporter = true
                            }
                        )
                    }
                }
            }
            .fileImporter(
                isPresented: $showTopicFileImporter,
                allowedContentTypes: Self.mediaFileTypes
            ) { result in
                if case .success(let url) = result, let idx = pendingTopicMediaIndex {
                    viewModel.attachMediaFromFileURL(url, forTopicIndex: idx)
                }
                pendingTopicMediaIndex = nil
            }
        }
        .padding(12)
        .background(Color.black.opacity(0.35))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .sheet(isPresented: Binding(
            get: { editingTopicIndex != nil },
            set: { if !$0 { editingTopicIndex = nil } }
        )) {
            if let idx = editingTopicIndex, viewModel.topics.indices.contains(idx) {
                TopicEditorSheet(
                    topic: $viewModel.topics[idx],
                    textFileTypes: Self.textFileTypes,
                    onImportTextFile: { url in
                        viewModel.importCueText(fromFileURL: url, forTopicIndex: idx)
                    }
                )
            }
        }
    }
}

private struct TopicRowCard: View {
    let index: Int
    let topic: TopicItem
    let isActive: Bool
    @Binding var pickerSelection: PhotosPickerItem?
    let onSelect: () -> Void
    let onEditNotes: () -> Void
    let onOpenFiles: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("0\(index + 1). \(topic.title)")
                    .font(.subheadline.weight(isActive ? .bold : .medium))
                    .lineLimit(1)
                Spacer()
                mediaStatusBadge
            }

            if !topic.scriptCue.isEmpty {
                Text(topic.scriptCue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 6) {
                PhotosPicker(selection: $pickerSelection, matching: .any(of: [.images, .videos])) {
                    Label("Photos", systemImage: "photo.badge.plus")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.09))
                        .clipShape(Capsule())
                }

                Button(action: onOpenFiles) {
                    Label("Files", systemImage: "folder")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.09))
                        .clipShape(Capsule())
                }

                Button(action: onEditNotes) {
                    Label("Cue", systemImage: "text.alignleft")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.09))
                        .clipShape(Capsule())
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isActive ? Color.cyan.opacity(0.18) : Color(uiColor: .secondarySystemBackground).opacity(0.55))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isActive ? Color.cyan : Color.white.opacity(0.08), lineWidth: isActive ? 1.5 : 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }

    @ViewBuilder
    private var mediaStatusBadge: some View {
        switch topic.mediaKind {
        case .none:
            Text("No Media")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .image:
            Label("IMG", systemImage: "photo")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.green)
        case .video:
            Label("VID", systemImage: "video")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.orange)
        }
    }
}

private struct TopicEditorSheet: View {
    @Binding var topic: TopicItem
    let textFileTypes: [UTType]
    let onImportTextFile: (URL) -> Void

    @State private var showCueFileImporter = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Topic Info") {
                    TextField("Title", text: $topic.title)
                    TextField("Teleprompter Cue", text: $topic.scriptCue, axis: .vertical)
                        .lineLimit(3...8)
                    Button {
                        showCueFileImporter = true
                    } label: {
                        Label("Import Cue from OneDrive / Files (.txt, .md, .rtf)", systemImage: "doc.text.fill")
                    }
                }

                Section("Visual Options") {
                    Picker("Layout Override", selection: $topic.layoutOverride) {
                        Text("Use Global Layout").tag(LayoutMode?.none)
                        ForEach(LayoutMode.allCases) { mode in
                            Text(mode.rawValue).tag(LayoutMode?.some(mode))
                        }
                    }
                    Toggle("Subtle Zoom on Still Images", isOn: $topic.kenBurnsEnabled)
                }
            }
            .navigationTitle("Edit Topic")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showCueFileImporter,
                allowedContentTypes: textFileTypes
            ) { result in
                if case .success(let url) = result {
                    onImportTextFile(url)
                }
            }
        }
    }
}
