import SwiftUI

struct RemoteControlSheet: View {
    @ObservedObject var remoteServer: PhoneRemoteServer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Text("Use Your Phone as a Wireless Remote")
                    .font(.title3.bold())

                Text("Make sure your phone is on the same Wi-Fi network as your iPad, then scan this QR code with your phone's camera.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                if let qr = remoteServer.makeQRCodeImage(), let urlStr = remoteServer.serverURLString {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 220, height: 220)
                        .padding(16)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16))

                    Text(urlStr)
                        .font(.headline.monospaced())
                        .foregroundStyle(.cyan)
                        .textSelection(.enabled)

                    Text(remoteServer.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.orange)
                        Text(remoteServer.statusMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        Button {
                            remoteServer.restart()
                        } label: {
                            Label("Retry Wi-Fi Server", systemImage: "arrow.clockwise")
                                .font(.headline)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                    }
                    .padding()
                }

                Spacer()
            }
            .padding()
            .navigationTitle("2nd Device Remote")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if !remoteServer.isRunning {
                    remoteServer.restart()
                } else {
                    remoteServer.refreshNetworkAddress()
                }
            }
        }
    }
}
