import AVFoundation
import Combine
import Foundation
import Security
import WebRTC

private struct ICEServerPayload: Decodable {
    let urls: URLList
    let username: String?
    let credential: String?

    struct URLList: Decodable {
        let values: [String]
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) {
                values = [value]
            } else {
                values = try container.decode([String].self)
            }
        }
    }
}

private struct ICEPayload: Decodable {
    let iceServers: [ICEServerPayload]
    let name: String?
}

private struct DescriptionPayload: Decodable {
    let type: String
    let sdp: String
}

// WebRTC 的 RTCSdpType.rawValue 是整数，而信令接口需要 "offer"/"answer" 这样的字符串。
private func sdpTypeName(_ type: RTCSdpType) -> String {
    switch type {
    case .offer: return "offer"
    case .answer: return "answer"
    case .prAnswer: return "pranswer"
    case .rollback: return "rollback"
    @unknown default: return "offer"
    }
}

// 只信任 App 内附带的 RelayMic 本地 CA；不全局关闭 TLS 校验。
final class LocalCATrust: NSObject, URLSessionDelegate {
    private let anchor: SecCertificate?

    override init() {
        var der: CFData?
        if let url = Bundle.main.url(forResource: "ca", withExtension: "pem"),
           let pem = try? String(contentsOf: url, encoding: .utf8) {
            let base64 = pem.replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
                .replacingOccurrences(of: "-----END CERTIFICATE-----", with: "")
                .split(whereSeparator: \.isWhitespace).joined()
            if let data = Data(base64Encoded: base64) {
                der = data as CFData
            }
        }
        anchor = der.flatMap { SecCertificateCreateWithData(nil, $0) }
        super.init()
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        var allowed = SecTrustEvaluateWithError(trust, nil)
        if !allowed, let anchor = anchor {
            SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            allowed = SecTrustEvaluateWithError(trust, nil)
        }
        if allowed {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

final class RelayMicClient: ObservableObject {
    @Published var server = UserDefaults.standard.string(forKey: "server") ?? "https://192.168.2.19:7420"
    @Published var isRecording = false
    @Published var status = "未开始"
    @Published var message = ""
    @Published var receivers: [String] = []
    /// 实际生效的音频会话配置名，便于在界面上确认降级路径。
    @Published var audioConfigNote = ""

    private let trust = LocalCATrust()
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.waitsForConnectivity = true
        return URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
    }()
    private var factory: RTCPeerConnectionFactory?
    private var audioTrack: RTCAudioTrack?
    private var connections: [String: ReceiverConnection] = [:]
    private var discoveryTimer: Timer?
    private var started = false

    deinit {
        discoveryTimer?.invalidate()
        connections.values.forEach { $0.stop() }
    }

    func start() {
        guard !isRecording else { return }
        guard let url = normalizedURL(server) else {
            fail("请输入 HTTPS 地址，例如 https://192.168.2.19:7420")
            return
        }
        UserDefaults.standard.set(url.absoluteString, forKey: serverKey)
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self, granted else {
                    self?.fail("麦克风权限被拒绝，请在 iPhone 设置中允许 RelayMic 使用麦克风")
                    return
                }
                self.begin(at: url)
            }
        }
    }

    func stop() {
        started = false
        isRecording = false
        discoveryTimer?.invalidate()
        discoveryTimer = nil
        connections.values.forEach { $0.stop() }
        connections.removeAll()
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        audioTrack = nil
        status = "已停止"
        message = ""
    }

    func resumeFromBackground() {
        guard started else { return }
        do {
            try configureAudioSession()
        } catch {
            status = "无法恢复音频会话：\(error.localizedDescription)"
            return
        }
        RTCAudioSession.sharedInstance().isAudioEnabled = true
        for connection in connections.values {
            connection.reconnectIfNeeded()
        }
        refreshReceivers()
    }

    private func begin(at url: URL) {
        do {
            try configureAudioSession()
        } catch {
            fail("无法启用后台音频会话：\(error.localizedDescription)")
            return
        }
        RTCInitializeSSL()
        let factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil)
        let track = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "relaymic-audio")
        track.isEnabled = true
        self.factory = factory
        audioTrack = track
        RTCAudioSession.sharedInstance().isAudioEnabled = true
        started = true
        isRecording = true
        status = "正在发现接收端…"
        message = "正在录音，可以锁屏；返回 App 会自动恢复连接"
        observeAudioNotifications()
        refreshReceivers()
        discoveryTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.refreshReceivers()
        }
    }

    // 不同 iOS 版本、不同音频路由（蓝牙耳机/车载/外接麦克风）下，
    // AVAudioSession 愿意接受的选项组合并不一致；任何一个不被接受的参数
    // 都会让 setCategory / setActive 直接返回 OSStatus -50（paramErr）。
    // 因此这里按"兼容性从高到低"逐个尝试，只要有一个成功就继续，
    // 全部失败时把每一步的错误码都带出来，方便定位。
    private struct AudioCandidate {
        let name: String
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
        let activate: Bool
    }

    private func audioCandidates() -> [AudioCandidate] {
        [
            // 最完整：允许蓝牙 A2DP 输出 + 默认走扬声器。
            AudioCandidate(name: "A2DP+外放", mode: .default,
                           options: [.allowBluetoothA2DP, .defaultToSpeaker], activate: true),
            // 通话类模式 + 传统蓝牙选项，部分设备只认这一组。
            AudioCandidate(name: "蓝牙+外放", mode: .voiceChat,
                           options: [.allowBluetooth, .defaultToSpeaker], activate: true),
            // 最小化选项：先保证能启动，其余交给 WebRTC 自己处理。
            AudioCandidate(name: "仅外放", mode: .default, options: [.defaultToSpeaker], activate: true),
            AudioCandidate(name: "无选项", mode: .default, options: [], activate: true),
            // 兜底：只设类别，激活交给 WebRTC（useManualAudio = false 时它会自行激活）。
            AudioCandidate(name: "仅设类别", mode: .default, options: [], activate: false),
        ]
    }

    private func configureAudioSession() throws {
        let rtcSession = RTCAudioSession.sharedInstance()
        // 由 WebRTC 自己管理音频单元的启停；我们只负责类别和激活。
        rtcSession.useManualAudio = false
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }

        let session = AVAudioSession.sharedInstance()
        var failures: [String] = []

        for candidate in audioCandidates() {
            do {
                try session.setCategory(.playAndRecord, mode: candidate.mode, options: candidate.options)
            } catch {
                failures.append("\(candidate.name)/设类别:\(osStatus(of: error))")
                continue
            }
            if candidate.activate {
                do {
                    try session.setActive(true, options: [])
                } catch {
                    failures.append("\(candidate.name)/激活:\(osStatus(of: error))")
                    continue
                }
            }
            audioConfigNote = candidate.name
            return
        }

        throw NSError(domain: "RelayMicAudio", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "已尝试全部音频配置均失败（" + failures.joined(separator: "；") + "）",
        ])
    }

    private func osStatus(of error: Error) -> String {
        let ns = error as NSError
        return ns.domain == NSOSStatusErrorDomain ? "OSStatus \(ns.code)" : "\(ns.domain) \(ns.code)"
    }

    private func observeAudioNotifications() {
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self, self.started,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.status = "音频被系统临时中断"
            case .ended:
                self.resumeFromBackground()
            @unknown default:
                break
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.resumeFromBackground()
        }
    }

    private func refreshReceivers() {
        guard started else { return }
        let base = normalizedURL(server) ?? URL(string: "https://192.168.2.19:7420")!
        var targets = [base]
        getJSON(URL(string: "/api/receivers", relativeTo: base)!) { [weak self] (result: Result<[String], Error>) in
            guard let self = self, self.started else { return }
            switch result {
            case .success(let found):
                targets.append(contentsOf: found.compactMap { self.normalizedURL($0) })
            case .failure:
                break
            }
            var unique: [String] = []
            for target in targets where !unique.contains(target.absoluteString) {
                unique.append(target.absoluteString)
            }
            self.receivers = unique
            self.connect(to: unique)
        }
    }

    private func connect(to targets: [String]) {
        guard let factory = factory, let track = audioTrack else { return }
        for target in targets {
            guard let url = URL(string: target), normalizedURL(target) != nil else { continue }
            if connections[target] == nil {
                let connection = ReceiverConnection(url: url, factory: factory, track: track, session: session) { [weak self] in
                    self?.updateStatus()
                }
                connections[target] = connection
                connection.connect()
            } else {
                connections[target]?.reconnectIfNeeded()
            }
        }
        updateStatus()
    }

    private func updateStatus() {
        guard isRecording else { return }
        if connections.isEmpty {
            status = "正在发现接收端…"
        } else if connections.values.contains(where: { $0.state == "connected" }) {
            status = "已连接 · 正在发送麦克风"
        } else if connections.values.contains(where: { $0.state.contains("连接") || $0.state.contains("协商") }) {
            status = "正在连接接收端…"
        } else {
            status = connections.values.map(\.state).joined(separator: "；")
        }
    }

    private func getJSON<T: Decodable>(_ url: URL, completion: @escaping (Result<T, Error>) -> Void) {
        session.dataTask(with: url) { data, response, error in
            if let error = error { completion(.failure(error)); return }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let data = data else {
                completion(.failure(NSError(domain: "RelayMic", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: "接收端返回异常"])))
                return
            }
            do { completion(.success(try JSONDecoder().decode(T.self, from: data))) }
            catch { completion(.failure(error)) }
        }.resume()
    }

    private func postDescription(_ description: RTCSessionDescription, to url: URL,
                                  completion: @escaping (Result<RTCSessionDescription, Error>) -> Void) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = ["type": sdpTypeName(description.type), "sdp": description.sdp]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        session.dataTask(with: request) { data, response, error in
            if let error = error { completion(.failure(error)); return }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let data = data else {
                completion(.failure(NSError(domain: "RelayMic", code: 2,
                                            userInfo: [NSLocalizedDescriptionKey: "接收端协商失败，请确认已安装并信任本地 CA"])))
                return
            }
            do {
                let answer = try JSONDecoder().decode(DescriptionPayload.self, from: data)
                guard answer.type == "answer" else { throw NSError(domain: "RelayMic", code: 3, userInfo: nil) }
                completion(.success(RTCSessionDescription(type: .answer, sdp: answer.sdp)))
            } catch { completion(.failure(error)) }
        }.resume()
    }

    private func normalizedURL(_ value: String) -> URL? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), url.scheme == "https", url.host != nil else { return nil }
        return URL(string: "/", relativeTo: url)?.absoluteURL
    }

    private let serverKey = "server"

    private func fail(_ text: String) {
        isRecording = false
        status = "无法开始"
        message = text
    }
}

private final class ReceiverConnection: NSObject, RTCPeerConnectionDelegate {
    let url: URL
    private let factory: RTCPeerConnectionFactory
    private let track: RTCAudioTrack
    private let session: URLSession
    private let onChange: () -> Void
    private var pc: RTCPeerConnection?
    private var retryTimer: Timer?
    private var retry = 0
    private var generation = 0
    private(set) var state = "等待连接"

    init(url: URL, factory: RTCPeerConnectionFactory, track: RTCAudioTrack,
         session: URLSession, onChange: @escaping () -> Void) {
        self.url = url
        self.factory = factory
        self.track = track
        self.session = session
        self.onChange = onChange
        super.init()
    }

    func connect() {
        retryTimer?.invalidate()
        retryTimer = nil
        generation += 1
        let current = generation
        state = "连接中…"
        DispatchQueue.main.async(onSelf: onChange)
        pc?.close()
        loadICE { [weak self] result in
            guard let self = self, self.generation == current else { return }
            var servers: [RTCIceServer] = []
            if case .success(let payload) = result {
                servers = payload.iceServers.map {
                    RTCIceServer(urlStrings: $0.urls.values, username: $0.username, credential: $0.credential)
                }
            }
            if servers.isEmpty {
                servers = [RTCIceServer(urlStrings: ["stun:stun.miwifi.com:3478"], username: nil, credential: nil)]
            }
            let configuration = RTCConfiguration()
            configuration.sdpSemantics = .unifiedPlan
            configuration.iceServers = servers
            let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            guard let connection = self.factory.peerConnection(with: configuration, constraints: constraints, delegate: self) else {
                self.scheduleRetry("无法创建连接")
                return
            }
            self.pc = connection
            // 直接以发送音轨创建 transceiver，方向在初始化时指定（direction 属性只读）。
            let initOptions = RTCRtpTransceiverInit()
            initOptions.direction = .sendOnly
            guard let transceiver = connection.addTransceiver(with: self.track, init: initOptions) else {
                self.scheduleRetry("无法创建音频发送通道")
                return
            }
            _ = transceiver
            self.makeOffer(connection: connection, generation: current)
        }
    }

    private func loadICE(completion: @escaping (Result<ICEPayload, Error>) -> Void) {
        let endpoint = url.appendingPathComponent("ice-config")
        session.dataTask(with: endpoint) { data, response, error in
            if let error = error { completion(.failure(error)); return }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let data = data else {
                completion(.failure(NSError(domain: "RelayMic", code: 10, userInfo: nil)))
                return
            }
            do { completion(.success(try JSONDecoder().decode(ICEPayload.self, from: data))) }
            catch { completion(.failure(error)) }
        }.resume()
    }

    private func makeOffer(connection: RTCPeerConnection, generation current: Int) {
        state = "协商中…"
        DispatchQueue.main.async(onSelf: onChange)
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        connection.offer(for: constraints) { [weak self] offer, error in
            guard let self = self, self.generation == current else { return }
            guard let offer = offer else { self.scheduleRetry(error?.localizedDescription ?? "创建协商失败"); return }
            connection.setLocalDescription(offer) { [weak self] error in
                guard let self = self, self.generation == current else { return }
                if let error = error { self.scheduleRetry(error.localizedDescription); return }
                self.waitForICE(connection: connection, generation: current) {
                    self.post(offer, generation: current)
                }
            }
        }
    }

    private func waitForICE(connection: RTCPeerConnection, generation current: Int, completion: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(3)
        func check() {
            guard self.generation == current else { return }
            if connection.iceGatheringState == .complete || Date() >= deadline {
                completion()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: check)
            }
        }
        check()
    }

    private func post(_ offer: RTCSessionDescription, generation current: Int) {
        let endpoint = url.appendingPathComponent("offer")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["type": sdpTypeName(offer.type), "sdp": offer.sdp])
        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self, self.generation == current else { return }
            if let error = error { self.scheduleRetry(error.localizedDescription); return }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let data = data,
                  let payload = try? JSONDecoder().decode(DescriptionPayload.self, from: data),
                  payload.type == "answer", let connection = self.pc else {
                self.scheduleRetry("接收端协商失败，请检查证书信任")
                return
            }
            connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: payload.sdp)) { [weak self] error in
                guard let self = self, self.generation == current else { return }
                if let error = error { self.scheduleRetry(error.localizedDescription) }
            }
        }.resume()
    }

    func reconnectIfNeeded() {
        guard let pc = pc else { connect(); return }
        if pc.connectionState == .failed || pc.connectionState == .closed || pc.iceConnectionState == .failed {
            connect()
        }
    }

    func stop() {
        generation += 1
        retryTimer?.invalidate()
        retryTimer = nil
        pc?.close()
        pc = nil
    }

    private func scheduleRetry(_ reason: String) {
        guard retryTimer == nil else { return }
        state = reason
        retry += 1
        let delay = min(pow(2, Double(min(retry, 4))), 15)
        DispatchQueue.main.async(onSelf: onChange)
        retryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.connect()
        }
    }

    private func setState(_ value: String) {
        guard state != value else { return }
        state = value
        DispatchQueue.main.async(onSelf: onChange)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        switch newState {
        case .connected, .completed:
            retry = 0
            setState("connected")
        case .checking:
            setState("连接中…")
        case .disconnected:
            setState("网络波动，等待恢复…")
        case .failed:
            scheduleRetry("连接失败")
        case .closed, .count:
            break
        @unknown default:
            break
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        if newState == .connected { retry = 0; setState("connected") }
        if newState == .failed { scheduleRetry("连接失败") }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
}

private extension DispatchQueue {
    func async(onSelf block: @escaping () -> Void) {
        async(execute: block)
    }
}
