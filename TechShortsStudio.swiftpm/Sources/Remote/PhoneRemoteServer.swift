import Foundation
import Network
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

final class PhoneRemoteServer: ObservableObject {
    @Published var serverURLString: String?
    @Published var isRunning = false
    @Published var statusMessage: String = "Starting local server..."
    @Published var connectedClientsCount = 0

    var stateProvider: (() -> RemoteStatePayload)?
    var onCommand: ((String) -> Void)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.techshorts.remote")
    private var activePort: UInt16 = 8765

    func start(port: UInt16 = 8765) {
        guard listener == nil else { return }
        activePort = port
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nwPort: NWEndpoint.Port = (port == 0) ? .any : (NWEndpoint.Port(rawValue: port) ?? 8765)
            let newListener = try NWListener(using: params, on: nwPort)
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.isRunning = true
                        if let boundPort = newListener.port?.rawValue, boundPort > 0 {
                            self.activePort = boundPort
                        }
                        self.refreshNetworkAddress()
                        self.statusMessage = "Listening on port \(self.activePort)"
                    case .waiting(let err):
                        self.isRunning = false
                        self.statusMessage = "Waiting for network permission (\(err.localizedDescription))"
                    case .failed(let err):
                        self.isRunning = false
                        self.listener?.cancel()
                        self.listener = nil
                        if port != 0 {
                            // Port 8765 might still be held by an earlier run; retry on an open port
                            self.start(port: 0)
                        } else {
                            self.statusMessage = "Server error: \(err.localizedDescription)"
                        }
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            newListener.start(queue: queue)
            self.listener = newListener
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
                self.statusMessage = "Could not start server: \(error.localizedDescription)"
            }
        }
    }

    func restart() {
        stop()
        start(port: 8765)
    }

    func refreshNetworkAddress() {
        if let ip = Self.localWiFiIPv4() {
            serverURLString = "http://\(ip):\(activePort)"
        } else {
            serverURLString = nil
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.isRunning = false
            self.serverURLString = nil
        }
    }

    func makeQRCodeImage() -> UIImage? {
        guard let urlString = serverURLString,
              let data = urlString.data(using: .ascii) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(data, forKey: "inputMessage")
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveData(on: connection, buffer: Data())
    }

    private func receiveData(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let error {
                _ = error
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if let requestEnd = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = accumulated[..<requestEnd.lowerBound]
                let bodyStart = requestEnd.upperBound
                let headerString = String(data: headerData, encoding: .utf8) ?? ""
                let contentLength = Self.parseContentLength(from: headerString)
                let currentBodyCount = accumulated.count - bodyStart

                if currentBodyCount >= contentLength {
                    let bodyData = accumulated[bodyStart..<(bodyStart + contentLength)]
                    self.routeRequest(header: headerString, body: Data(bodyData), connection: connection)
                    return
                }
            }

            if isComplete {
                connection.cancel()
            } else {
                self.receiveData(on: connection, buffer: accumulated)
            }
        }
    }

    private func routeRequest(header: String, body: Data, connection: NWConnection) {
        let firstLine = header.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.components(separatedBy: " ")
        let method = parts.first ?? "GET"
        let path = parts.count > 1 ? parts[1] : "/"

        if method == "GET" && path == "/state" {
            let payload = stateProvider?() ?? RemoteStatePayload(
                isRecording: false,
                elapsedSeconds: 0,
                targetSeconds: 165,
                maxSeconds: 180,
                activeTopicIndex: 0,
                totalTopics: 5,
                currentTopicTitle: "Topic 1",
                currentTopicCue: "",
                nextTopicTitle: "Topic 2",
                layoutMode: LayoutMode.floatingCutout.rawValue,
                micName: "Ready"
            )
            let json = (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
            sendResponse(connection: connection, status: "200 OK", contentType: "application/json", body: json)
            return
        }

        if method == "POST" && path == "/command" {
            if let cmd = try? JSONDecoder().decode(RemoteCommandPayload.self, from: body) {
                DispatchQueue.main.async {
                    self.onCommand?(cmd.action)
                }
            }
            sendResponse(connection: connection, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8))
            return
        }

        let htmlData = Data(Self.remoteHTML.utf8)
        sendResponse(connection: connection, status: "200 OK", contentType: "text/html; charset=utf-8", body: htmlData)
    }

    private func sendResponse(connection: NWConnection, status: String, contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func parseContentLength(from header: String) -> Int {
        for line in header.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                return Int(val) ?? 0
            }
        }
        return 0
    }

    private static func localWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var preferredEn0: String?
        var otherEn: String?
        var fallbackPrivate: String?

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let flags = Int32(interface.ifa_flags)
            guard (flags & Int32(IFF_UP)) != 0,
                  (flags & Int32(IFF_LOOPBACK)) == 0,
                  let addr = interface.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            let name = String(cString: interface.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let res = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                socklen_t(0),
                NI_NUMERICHOST
            )
            guard res == 0 else { continue }
            let ip = String(cString: hostname)
            guard !ip.isEmpty, !ip.hasPrefix("169.254.") else { continue }

            if name == "en0" {
                preferredEn0 = ip
                break
            } else if name.hasPrefix("en") || name.hasPrefix("bridge") {
                if otherEn == nil { otherEn = ip }
            } else if fallbackPrivate == nil {
                fallbackPrivate = ip
            }
        }
        return preferredEn0 ?? otherEn ?? fallbackPrivate
    }

    private static let remoteHTML = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no" />
      <title>TechShorts Remote</title>
      <style>
        * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
        body { margin: 0; background: #0b0f17; color: #f4f7fb; padding: 18px; display: flex; flex-direction: column; min-height: 100dvh; gap: 14px; }
        .card { background: #141b29; border: 1px solid #243047; border-radius: 16px; padding: 14px; }
        .row { display: flex; justify-content: space-between; align-items: center; gap: 10px; }
        .timer { font-size: 32px; font-weight: 800; font-variant-numeric: tabular-nums; }
        .warn { color: #fbbf24; }
        .danger { color: #f87171; }
        .badge { padding: 5px 10px; border-radius: 999px; font-size: 12px; font-weight: 700; background: #1e293b; color: #38bdf8; }
        .rec-dot { width: 10px; height: 10px; border-radius: 50%; background: #ef4444; display: inline-block; margin-right: 6px; }
        .cue { font-size: 16px; line-height: 1.4; color: #cbd5e1; margin-top: 6px; }
        .next-btn { flex: 1; min-height: 180px; border: none; border-radius: 22px; background: linear-gradient(135deg, #06b6d4, #2563eb); color: white; font-size: 28px; font-weight: 800; letter-spacing: 0.3px; cursor: pointer; }
        .next-btn:active { transform: scale(0.98); opacity: 0.9; }
        .sub-grid { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: 10px; }
        .sub-btn { padding: 16px 10px; border-radius: 14px; border: 1px solid #2a3750; background: #161f30; color: #f8fafc; font-size: 14px; font-weight: 700; cursor: pointer; }
        .rec-btn { background: #991b1b; border-color: #ef4444; }
      </style>
    </head>
    <body>
      <div class="card row">
        <div>
          <div style="font-size:12px;color:#94a3b8;">TOTAL TIME (MAX 03:00)</div>
          <div id="timer" class="timer">00:00</div>
        </div>
        <div id="recBadge" class="badge">STANDBY</div>
      </div>

      <div class="card">
        <div class="row">
          <strong id="topicLabel" style="font-size:18px;">Topic 1 / 5</strong>
          <span id="layoutLabel" class="badge">Floating</span>
        </div>
        <div id="cueText" class="cue">Load script notes on your iPad...</div>
        <div id="nextUp" style="margin-top:10px;font-size:13px;color:#94a3b8;">Next up: Topic 2</div>
      </div>

      <button class="next-btn" onclick="sendCmd('next')">NEXT TOPIC &rarr;</button>

      <div class="sub-grid">
        <button class="sub-btn" onclick="sendCmd('prev')">&larr; Prev</button>
        <button class="sub-btn" onclick="sendCmd('layout')">Layout</button>
        <button id="recBtn" class="sub-btn rec-btn" onclick="sendCmd('toggleRecord')">REC</button>
      </div>

      <script>
        function fmt(sec) {
          const s = Math.max(0, Math.floor(sec));
          const m = String(Math.floor(s / 60)).padStart(2, '0');
          const r = String(s % 60).padStart(2, '0');
          return m + ':' + r;
        }
        async function sendCmd(action) {
          if (navigator.vibrate) navigator.vibrate(25);
          await fetch('/command', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ action })
          });
          poll();
        }
        async function poll() {
          try {
            const res = await fetch('/state');
            const st = await res.json();
            const timerEl = document.getElementById('timer');
            timerEl.textContent = fmt(st.elapsedSeconds) + ' / ' + fmt(st.targetSeconds);
            timerEl.className = 'timer' + (st.elapsedSeconds >= 170 ? ' danger' : (st.elapsedSeconds >= 150 ? ' warn' : ''));
            document.getElementById('recBadge').innerHTML = st.isRecording ? '<span class="rec-dot"></span>REC' : 'STANDBY';
            document.getElementById('recBtn').textContent = st.isRecording ? 'STOP' : 'REC';
            document.getElementById('topicLabel').textContent = (st.activeTopicIndex + 1) + '/' + st.totalTopics + ': ' + st.currentTopicTitle;
            document.getElementById('cueText').textContent = st.currentTopicCue || 'No cue text';
            document.getElementById('nextUp').textContent = 'Next up: ' + st.nextTopicTitle;
            document.getElementById('layoutLabel').textContent = st.layoutMode;
          } catch (e) {}
        }
        setInterval(poll, 250);
        poll();
      </script>
    </body>
    </html>
    """
}
