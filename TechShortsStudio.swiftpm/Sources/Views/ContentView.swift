import SwiftUI

struct ContentView: View {
    @StateObject private var viewModel = StudioViewModel()
    @State private var dragStartOffset: CGSize?
    @State private var pinchStartScale: CGFloat?
    @State private var isFocusMode: Bool = false
    @State private var teleprompterHeight: CGFloat = 120
    @State private var dragStartTeleprompterHeight: CGFloat?
    @State private var teleprompterFontSize: CGFloat = 18

    var body: some View {
        ZStack {
            Color(red: 0.05, green: 0.07, blue: 0.11).ignoresSafeArea()

            // Global keyboard & Bluetooth clicker shortcuts (works regardless of which panel was tapped)
            HStack(spacing: 0) {
                Button("") { viewModel.nextTopic() }
                    .keyboardShortcut(.space, modifiers: [])
                Button("") { viewModel.nextTopic() }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Button("") { viewModel.nextTopic() }
                    .keyboardShortcut(.downArrow, modifiers: [])
                Button("") { viewModel.nextTopic() }
                    .keyboardShortcut(.pageDown, modifiers: [])
                Button("") { viewModel.previousTopic() }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button("") { viewModel.previousTopic() }
                    .keyboardShortcut(.upArrow, modifiers: [])
                Button("") { viewModel.previousTopic() }
                    .keyboardShortcut(.pageUp, modifiers: [])
                Button("") { viewModel.toggleRecording() }
                    .keyboardShortcut("r", modifiers: [])
                Button("") { viewModel.toggleLayout() }
                    .keyboardShortcut("l", modifiers: [])
            }
            .opacity(0.001)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            VStack(spacing: 12) {
                TopStatusBarView(
                    viewModel: viewModel,
                    cameraEngine: viewModel.cameraEngine,
                    isFocusMode: $isFocusMode
                )

                HStack(spacing: 14) {
                    if !isFocusMode {
                        TopicQueueSidebar(viewModel: viewModel)
                            .frame(width: 270)
                    }

                    centerStagePreview
                        .frame(maxWidth: .infinity)

                    if !isFocusMode {
                        RightControlsPanelView(
                            viewModel: viewModel,
                            cameraEngine: viewModel.cameraEngine
                        )
                        .frame(width: 250)
                    }
                }
                .frame(maxHeight: .infinity)
                .animation(.easeInOut(duration: 0.2), value: isFocusMode)
            }
            .padding(14)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            viewModel.startStudio()
        }
        .onDisappear {
            viewModel.stopStudio()
        }
        .sheet(isPresented: $viewModel.showCaptionSheet) {
            CaptionReviewSheet(
                viewModel: viewModel,
                recorder: viewModel.recorder,
                speechEngine: viewModel.speechEngine
            )
        }
        .sheet(isPresented: $viewModel.showRemoteSheet) {
            RemoteControlSheet(remoteServer: viewModel.remoteServer)
        }
        .sheet(isPresented: $viewModel.showIntroPreviewSheet) {
            if let introURL = viewModel.introClipURL {
                IntroPreviewSheet(
                    introURL: introURL,
                    durationSeconds: viewModel.introDurationSeconds
                )
            }
        }
        .alert("TechShorts Studio", isPresented: Binding(
            get: { viewModel.alertMessage != nil },
            set: { if !$0 { viewModel.alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { viewModel.alertMessage = nil }
        } message: {
            Text(viewModel.alertMessage ?? "")
        }
    }

    private var centerStagePreview: some View {
        VStack(spacing: 8) {
            // Resizable Top Teleprompter right beneath the landscape iPad camera lens
            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    Text(
                        viewModel.isPlayingIntroInTake
                            ? "00. INTRO VOICEOVER"
                            : "Topic \(viewModel.activeTopicIndex + 1)/\(viewModel.topics.count): \(viewModel.currentTopic.title)"
                    )
                    .font(.caption.weight(.bold))
                    .foregroundStyle(viewModel.isPlayingIntroInTake ? .orange : .cyan)
                    .lineLimit(1)

                    Spacer()

                    HStack(spacing: 6) {
                        Button {
                            teleprompterFontSize = max(14, teleprompterFontSize - 2)
                        } label: {
                            Text("A-")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(0.1))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }

                        Button {
                            teleprompterFontSize = min(28, teleprompterFontSize + 2)
                        } label: {
                            Text("A+")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(0.1))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }

                    Text(formatMMSS(viewModel.topicElapsedSeconds))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(
                            viewModel.isPlayingIntroInTake
                                ? (viewModel.introScriptCue.isEmpty ? "Speak your intro voiceover now..." : viewModel.introScriptCue)
                                : (viewModel.currentTopic.scriptCue.isEmpty ? "No cue loaded for \(viewModel.currentTopic.title). Tap Cue to write or import from OneDrive." : viewModel.currentTopic.scriptCue)
                        )
                        .font(.system(size: teleprompterFontSize, weight: .medium))
                        .lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("cueTop")
                    }
                    .onChange(of: viewModel.activeTopicIndex) { _ in
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("cueTop", anchor: .top)
                        }
                    }
                }
                .frame(height: teleprompterHeight)

                // Drag handle to resize teleprompter height smoothly
                HStack {
                    Spacer()
                    Capsule()
                        .fill(Color.white.opacity(0.35))
                        .frame(width: 44, height: 5)
                    Spacer()
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            if dragStartTeleprompterHeight == nil {
                                dragStartTeleprompterHeight = teleprompterHeight
                            }
                            let base = dragStartTeleprompterHeight ?? 120
                            teleprompterHeight = min(360, max(64, base + value.translation.height))
                        }
                        .onEnded { _ in
                            dragStartTeleprompterHeight = nil
                        }
                )
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 4)
            .background(Color.white.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            // 9:16 Live Metal Output Canvas (plus slim Focus Mode action strip when sidebars are hidden)
            HStack(spacing: 16) {
                MetalPreviewView(
                    target: viewModel.previewTarget,
                    mtlDevice: viewModel.compositor.mtlDevice
                )
                .aspectRatio(9.0 / 16.0, contentMode: .fit)
                .overlay(
                    GeometryReader { geo in
                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture()
                                    .onChanged { value in
                                        guard viewModel.currentTopic.mediaKind != .none else { return }
                                        if dragStartOffset == nil {
                                            dragStartOffset = CGSize(
                                                width: viewModel.currentTopic.mediaOffsetX,
                                                height: viewModel.currentTopic.mediaOffsetY
                                            )
                                        }
                                        let base = dragStartOffset ?? .zero
                                        let pxPerPt = 1080.0 / max(geo.size.width, 1)
                                        viewModel.updateActiveMediaTransform(
                                            offsetX: base.width + value.translation.width * pxPerPt,
                                            offsetY: base.height - value.translation.height * pxPerPt
                                        )
                                    }
                                    .onEnded { _ in
                                        dragStartOffset = nil
                                    }
                            )
                            .simultaneousGesture(
                                MagnificationGesture()
                                    .onChanged { value in
                                        guard viewModel.currentTopic.mediaKind != .none else { return }
                                        if pinchStartScale == nil {
                                            pinchStartScale = viewModel.currentTopic.mediaScale
                                        }
                                        let baseScale = pinchStartScale ?? 1.0
                                        viewModel.updateActiveMediaTransform(scale: baseScale * value)
                                    }
                                    .onEnded { _ in
                                        pinchStartScale = nil
                                    }
                            )
                            .onTapGesture(count: 2) {
                                viewModel.resetActiveMediaTransform()
                            }
                    }
                )
                .overlay(alignment: .bottom) {
                    if viewModel.currentTopic.mediaKind != .none && !viewModel.isRecording {
                        Text("Drag & pinch media • Double-tap to reset")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.6))
                            .clipShape(Capsule())
                            .padding(.bottom, 8)
                            .allowsHitTesting(false)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 22))
                .overlay(
                    RoundedRectangle(cornerRadius: 22)
                        .stroke(viewModel.isRecording ? Color.red : Color.white.opacity(0.18), lineWidth: viewModel.isRecording ? 3 : 1.5)
                )
                .shadow(color: .black.opacity(0.45), radius: 16)

                if isFocusMode {
                    VStack(spacing: 12) {
                        Button {
                            viewModel.toggleRecording()
                        } label: {
                            Label(
                                viewModel.isRecording ? "STOP" : "REC",
                                systemImage: viewModel.isRecording ? "stop.circle.fill" : "record.circle"
                            )
                            .font(.headline)
                            .frame(width: 130)
                            .padding(.vertical, 14)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(viewModel.isRecording ? .red : .pink)

                        Button {
                            viewModel.nextTopic()
                        } label: {
                            Text("NEXT →")
                                .font(.headline.weight(.heavy))
                                .frame(width: 130)
                                .padding(.vertical, 22)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)

                        Button {
                            viewModel.previousTopic()
                        } label: {
                            Text("← Prev")
                                .font(.subheadline.weight(.semibold))
                                .frame(width: 130)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(10)
        .background(Color.black.opacity(0.25))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func formatMMSS(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct TopStatusBarView: View {
    @ObservedObject var viewModel: StudioViewModel
    @ObservedObject var cameraEngine: CameraSegmentationEngine
    @Binding var isFocusMode: Bool

    var body: some View {
        HStack(spacing: 14) {
            Label("TechShorts Studio", systemImage: "video.badge.waveform")
                .font(.headline)
                .foregroundStyle(.white)

            // External Mic Check + Live VU Bar
            HStack(spacing: 8) {
                Image(systemName: "mic.fill")
                    .foregroundStyle(.cyan)
                Text(cameraEngine.activeMicName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.15))
                        Capsule()
                            .fill(cameraEngine.audioLevel > 0.85 ? Color.red : Color.green)
                            .frame(width: geo.size.width * CGFloat(cameraEngine.audioLevel))
                    }
                }
                .frame(width: 72, height: 7)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.08))
            .clipShape(Capsule())

            Spacer()

            // Live FPS Pill
            Text(String(format: "%.0f FPS", cameraEngine.activeFPS))
                .font(.caption.monospacedDigit().weight(.bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(cameraEngine.activeFPS >= 55 ? Color.green.opacity(0.22) : Color.orange.opacity(0.22))
                .foregroundStyle(cameraEngine.activeFPS >= 55 ? Color.green : Color.orange)
                .clipShape(Capsule())

            // Total Elapsed Timer with 2:45 target / 3:00 cap warning
            HStack(spacing: 6) {
                Circle()
                    .fill(viewModel.isRecording ? Color.red : Color.gray)
                    .frame(width: 9, height: 9)
                Text("\(formatMMSS(viewModel.elapsedSeconds)) / 02:45")
                    .font(.subheadline.monospacedDigit().weight(.bold))
                    .foregroundStyle(timerColor)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.08))
            .clipShape(Capsule())

            // Focus Mode Toggle (collapses sidebars so teleprompter widens under camera)
            Button {
                isFocusMode.toggle()
            } label: {
                Label(
                    isFocusMode ? "Show Panels" : "Focus Mode",
                    systemImage: isFocusMode ? "sidebar.squares.left" : "arrow.up.left.and.arrow.down.right"
                )
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
            .buttonStyle(.bordered)
            .tint(isFocusMode ? .orange : .white)

            // Phone Remote Button
            Button {
                viewModel.showRemoteSheet = true
            } label: {
                Label("Phone Remote", systemImage: "iphone.radiowaves.left.and.right")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
            }
            .buttonStyle(.bordered)
            .tint(.cyan)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.4))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var timerColor: Color {
        if viewModel.elapsedSeconds >= 170 { return .red }
        if viewModel.elapsedSeconds >= 150 { return .yellow }
        return .white
    }

    private func formatMMSS(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct RightControlsPanelView: View {
    @ObservedObject var viewModel: StudioViewModel
    @ObservedObject var cameraEngine: CameraSegmentationEngine

    var body: some View {
        VStack(spacing: 14) {
            // Record / Stop Primary Action
            Button {
                viewModel.toggleRecording()
            } label: {
                Label(
                    viewModel.isRecording ? "STOP & REVIEW" : "START RECORDING",
                    systemImage: viewModel.isRecording ? "stop.circle.fill" : "record.circle"
                )
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isRecording ? .red : .pink)

            // Giant Thumb-Friendly Next Topic Button
            Button {
                viewModel.nextTopic()
            } label: {
                VStack(spacing: 4) {
                    Text("NEXT TOPIC →")
                        .font(.title3.weight(.heavy))
                    Text("Space / Right Arrow / Phone")
                        .font(.caption2)
                        .opacity(0.85)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)

            // Hardware Cutout & Media Controls
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("CUTOUT & LAYOUT")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)

                    Picker("Layout", selection: $viewModel.globalLayout) {
                        ForEach(LayoutMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Toggle("Hardware Green Screen", isOn: $cameraEngine.cutoutEnabled)
                        .font(.subheadline)

                    if viewModel.globalLayout == .floatingCutout {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Cutout Size")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Slider(value: $viewModel.cutoutScale, in: 0.1...0.95)
                                .tint(.cyan)
                        }

                        Picker("Position", selection: $viewModel.cutoutPosition) {
                            ForEach(CutoutPosition.allCases) { pos in
                                Text(pos.rawValue).tag(pos)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Picker("Vision Quality", selection: $cameraEngine.segmentationQuality) {
                        ForEach(SegmentationQualityOption.allCases) { q in
                            Text(q.rawValue).tag(q)
                        }
                    }
                    .pickerStyle(.menu)

                    Toggle("M2 GPU Edge Polish", isOn: $viewModel.edgePolishEnabled)
                        .font(.caption.weight(.medium))

                    Toggle("Temporal Anti-Flicker", isOn: $cameraEngine.temporalSmoothingEnabled)
                        .font(.caption.weight(.medium))

                    if viewModel.edgePolishEnabled {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "Halo Tighten: %.1fpx", viewModel.edgeTighten))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Slider(value: $viewModel.edgeTighten, in: 0.0...3.0)
                                .tint(.cyan)
                        }
                    }

                    if viewModel.globalLayout == .floatingCutout {
                        Toggle("Cutout Shadow", isOn: $viewModel.cutoutShadowEnabled)
                            .font(.caption.weight(.medium))
                    }

                    if viewModel.currentTopic.mediaKind != .none {
                        Divider().overlay(Color.white.opacity(0.15))

                        HStack {
                            Text(String(format: "Media Size: %.2fx", viewModel.currentTopic.mediaScale))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Reset") {
                                viewModel.resetActiveMediaTransform()
                            }
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.cyan)
                        }

                        Slider(
                            value: Binding(
                                get: { viewModel.currentTopic.mediaScale },
                                set: { viewModel.updateActiveMediaTransform(scale: $0) }
                            ),
                            in: 0.25...3.5
                        )
                        .tint(.cyan)
                    }
                }
                .padding(12)
                .background(Color.white.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            if viewModel.recordedTakeURL != nil && !viewModel.isRecording {
                Button {
                    viewModel.showCaptionSheet = true
                } label: {
                    Label("Reopen Last Export", systemImage: "captions.bubble")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(Color.black.opacity(0.35))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}
