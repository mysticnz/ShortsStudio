import SwiftUI

struct CaptionReviewSheet: View {
    @ObservedObject var viewModel: StudioViewModel
    @ObservedObject var recorder: VideoRecorderEngine
    @ObservedObject var speechEngine: SpeechCaptionEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                HStack {
                    Toggle("Burn Captions into Final 60fps Video", isOn: $viewModel.burnCaptionsOnExport)
                        .font(.headline)
                    Spacer()
                    Button {
                        Task { await viewModel.retranscribeLastTake() }
                    } label: {
                        Label("Re-Transcribe", systemImage: "waveform")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .disabled(speechEngine.isTranscribing || viewModel.recordedTakeURL == nil)
                }
                .padding()
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))

                if speechEngine.isTranscribing {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Transcribing your audio on-device...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if viewModel.captionChunks.isEmpty {
                    VStack(spacing: 10) {
                        Text("No speech captions detected.")
                            .font(.headline)
                        Text(speechEngine.statusMessage ?? "You can tap Re-Transcribe or add cues manually below.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            viewModel.captionChunks.append(
                                CaptionChunk(text: "New caption", startTime: 0, endTime: 2.0)
                            )
                        } label: {
                            Label("Add Manual Caption", systemImage: "plus.circle")
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section("Tap any cue to fix tech names (e.g. M4, NVIDIA, OpenAI)") {
                            ForEach($viewModel.captionChunks) { $chunk in
                                HStack(spacing: 12) {
                                    Text(formatTime(chunk.startTime))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.cyan)
                                        .frame(width: 52, alignment: .leading)

                                    TextField("Caption text", text: $chunk.text)
                                        .textFieldStyle(.roundedBorder)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }

                // Export progress or finished controls
                if recorder.isExporting {
                    VStack(spacing: 8) {
                        ProgressView(value: recorder.exportProgress)
                        Text("Stitching Intro + Burning Captions (60fps)... \(Int(recorder.exportProgress * 100))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                } else if let exportedURL = viewModel.exportedVideoURL {
                    HStack(spacing: 12) {
                        Button {
                            Task { await viewModel.saveExportedToPhotos() }
                        } label: {
                            Label("Save to Photos", systemImage: "square.and.arrow.down")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)

                        ShareLink(item: exportedURL) {
                            Label("Share / Files", systemImage: "square.and.arrow.up")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    Button {
                        Task { await viewModel.exportFinalVideo() }
                    } label: {
                        Label("Render Final 60fps Short", systemImage: "sparkles.tv")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                }
            }
            .padding()
            .navigationTitle("Review & Export Short")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
