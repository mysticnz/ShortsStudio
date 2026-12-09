import SwiftUI
import AVKit

struct IntroPreviewSheet: View {
    let introURL: URL
    let durationSeconds: Double

    @State private var player: AVPlayer?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let player {
                    VideoPlayer(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16)
                                .stroke(Color.white.opacity(0.15), lineWidth: 1)
                        )
                } else {
                    ProgressView("Loading Intro...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                HStack {
                    Label(introURL.lastPathComponent, systemImage: "film")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(String(format: "%.2fs", durationSeconds))
                        .font(.caption.monospacedDigit().weight(.bold))
                        .foregroundStyle(.cyan)
                }

                Button {
                    player?.seek(to: .zero)
                    player?.play()
                } label: {
                    Label("Replay Intro", systemImage: "arrow.counterclockwise.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
            }
            .padding()
            .navigationTitle("Intro Clip Preview")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                let avPlayer = AVPlayer(url: introURL)
                self.player = avPlayer
                avPlayer.play()
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
        }
    }
}
