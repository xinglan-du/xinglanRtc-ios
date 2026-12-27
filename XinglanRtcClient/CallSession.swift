import SwiftUI
import AVFoundation
@preconcurrency import WebRTC

struct Publication {
    var mic = false
    var camera = false
    var muted = false
}

/// 每次连接独立持有信令、媒体与超时任务。重连只继承用户的发布选择。
@MainActor @Observable
final class CallSession {
    private enum Event {
        case message(String), publish, flip
    }
    private let events = AsyncStream<Event>.makeStream()
    private let media = Media()
    private let socket: URLSessionWebSocketTask
    private let transport: URLSession
    private let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    private var peer: RTCPeerConnection?
    private var endpoint: String?
    private var pending = false
    private var hasNegotiated = false
    private var rejected = false
    private var closed = false
    private var deadline: ContinuousClock.Instant? = .now + .seconds(30)
    private var disconnected: ContinuousClock.Instant?
    private var tasks = [Task<Void, Never>]()
    private var failure: ((String, Publication) -> Void)?
    private var connected: (() -> Void)?
    private(set) var publication: Publication
    private(set) var ready = false
    private(set) var asking = false
    private(set) var phase = "正在连接"
    private(set) var ice = ""
    private(set) var stats = ""
    private(set) var notice = ""
    private(set) var remote = [String: RTCVideoTrack]()
    private(set) var preview: RTCVideoTrack?
    private(set) var mirror = true

    init(url: URL, publication: Publication) {
        self.publication = publication
        transport = URLSession(configuration: .ephemeral, delegate: RedirectGuard(), delegateQueue: nil)
        socket = transport.webSocketTask(with: url)
    }

    func start(connected: @escaping () -> Void, failure: @escaping (String, Publication) -> Void) {
        self.connected = connected
        self.failure = failure
        socket.resume()
        tasks = [
            Task { await receive() },
            Task { await process() },
            Task { await monitor() },
            Task { await heartbeat() }
        ]
    }

    func close() {
        guard !closed else { return }
        closed = true
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        events.continuation.finish()
        socket.cancel(with: .goingAway, reason: nil)
        transport.invalidateAndCancel()
        peer?.close()
        peer = nil
        media.close()
        remote = [:]
        preview = nil
        failure = nil
        connected = nil
    }

    private func fail(_ reason: String) {
        guard !closed else { return }
        let notify = failure
        close()
        notify?(reason, publication)
    }

    private func receive() async {
        do {
            try await socket.send(.string(Signal.initial))
            guard !closed else { return }
            phase = "申请端点"
            while !closed {
                if case let .string(text) = try await socket.receive() {
                    events.continuation.yield(.message(text))
                }
            }
        } catch { fail("信令连接失败或服务端断开") }
    }

    private func heartbeat() async {
        do {
            while !closed {
                try await Task.sleep(for: .seconds(15))
                guard deadlineForPing == nil else { fail("信令心跳超时"); return }
                deadlineForPing = .now + .seconds(15)
                socket.sendPing { [weak self] error in
                    let failed = error != nil
                    Task { @MainActor in
                        if failed { self?.fail("信令心跳失败") }
                        self?.deadlineForPing = nil
                    }
                }
            }
        } catch { fail("信令心跳失败") }
    }

    private var deadlineForPing: ContinuousClock.Instant?

    // 单一消费循环避免在等待原生 SDP 回调时并发操作同一连接。
    private func process() async {
        do {
            for await event in events.stream {
                try Task.checkCancellation()
                switch event {
                case .message(let text):
                    switch try Signal.decode(text, endpoint: endpoint) {
                    case .initialized(let id):
                        let config = RTCConfiguration()
                        config.sdpSemantics = .unifiedPlan
                        config.iceServers = []
                        peer = Media.factory.peerConnection(with: config, constraints: constraints, delegate: nil)
                        guard let peer else { throw CallError("无法创建媒体连接") }
                        endpoint = id
                        // 空房间不会下发初始 Offer，拿到端点后即可发布或恢复重连前的轨道。
                        deadline = nil
                        ready = true
                        try await publish(peer, retry: false)
                    case .description(let sdp, let offer):
                        if let peer { try await negotiate(peer, sdp: sdp, offer: offer) }
                    case nil: break
                    }
                case .publish:
                    if let peer { try await publish(peer, retry: false) }
                case .flip:
                    guard publication.camera, preview != nil else { continue }
                    do {
                        try await media.start(front: !media.front)
                        mirror = media.front
                        notice = ""
                    } catch { notice = "无法切换相机" }
                }
            }
        } catch { fail((error as? CallError)?.reason ?? "协商或采集失败") }
    }

    private func negotiate(_ pc: RTCPeerConnection, sdp: String, offer: Bool) async throws {
        if !offer && (!pending || pc.signalingState != .haveLocalOffer) { return }
        let retry = offer && pending
        deadline = .now + .seconds(10)
        if retry {
            // 服务端订阅优先，回答后重新提交本地发布意图。
            try await pc.setLocalDescription(RTCSessionDescription(type: .rollback, sdp: ""))
            try Task.checkCancellation()
        }
        try await pc.setRemoteDescription(RTCSessionDescription(type: offer ? .offer : .answer, sdp: sdp))
        try Task.checkCancellation()
        if offer { try await send(pc, offer: false) }
        pending = false
        deadline = nil
        hasNegotiated = true
        (remote, rejected) = media.sync(pc, sdp: sdp)
        try await publish(pc, retry: retry)
    }

    private func send(_ pc: RTCPeerConnection, offer: Bool) async throws {
        guard let endpoint else { throw CallError("缺少端点") }
        deadline = .now + .seconds(10)
        let local = try await (offer ? pc.offer(for: constraints) : pc.answer(for: constraints))
        try Task.checkCancellation()
        deadline = .now + .seconds(10)
        try await pc.setLocalDescription(local)
        try Task.checkCancellation()
        guard let sdp = pc.localDescription?.sdp else { throw CallError("缺少本地 SDP") }
        try await socket.send(.string(try Signal.encode(sdp, offer: offer, endpoint: endpoint)))
        try Task.checkCancellation()
    }

    private func publish(_ pc: RTCPeerConnection, retry: Bool) async throws {
        guard ready, !pending, pc.signalingState == .stable else { return }
        phase = rejected ? "部分发布未被接受" : "端点 " + (endpoint ?? "")
        let intent = publication
        deadline = .now + .seconds(10)
        let changed: Bool
        do {
            changed = try await media.update(pc: pc, mic: intent.mic, muted: intent.muted,
                                             camera: intent.camera, retry: retry)
        } catch let error as CallError where error.reason == "相机不可用" {
            try Task.checkCancellation()
            notice = error.reason
            publication.camera = false
            try await publish(pc, retry: true)
            return
        }
        try Task.checkCancellation()
        deadline = nil
        preview = publication.camera ? media.video : nil
        mirror = media.front
        applyControls()
        // 首次打开相机失败时，重试可能没有任何媒体行，避免发送空 Offer。
        if changed && !pc.transceivers.isEmpty {
            phase = "发布协商中"
            try await send(pc, offer: true)
            pending = true
            deadline = .now + .seconds(30)
        }
    }

    func toggle(_ kind: AVMediaType) async {
        guard ready, !closed, !asking else { return }
        let opening = kind == .audio ? !publication.mic : !publication.camera
        notice = ""
        if opening {
            asking = true
            let allowed = await AVCaptureDevice.requestAccess(for: kind)
            asking = false
            guard !closed else { return }
            guard allowed else { notice = "权限未授予，请在设置中允许后重试"; return }
        }
        if kind == .audio {
            publication.mic.toggle()
            publication.muted = false
        } else {
            publication.camera.toggle()
            if !publication.camera { preview = nil }
        }
        applyControls()
        events.continuation.yield(.publish)
    }

    private func applyControls() {
        media.enable(mic: publication.mic && !publication.muted, camera: publication.camera)
    }

    func mute() {
        guard publication.mic else { return }
        publication.muted.toggle()
        applyControls()
    }

    func flip() { events.continuation.yield(.flip) }

    private func monitor() async {
        var nextStats: ContinuousClock.Instant?
        while !closed {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            let now = ContinuousClock.now
            if let deadlineForPing, now >= deadlineForPing { fail("信令心跳超时"); return }
            if let deadline, now >= deadline {
                fail(pending ? "等待 Answer 超时" : ready ? "媒体协商超时" : "初始化超时")
                return
            }
            guard let pc = peer else { continue }
            let names = ["NEW", "CHECKING", "CONNECTED", "COMPLETED", "FAILED", "DISCONNECTED", "CLOSED"]
            let index = pc.iceConnectionState.rawValue
            if names.indices.contains(index) { ice = "ICE " + names[index] }
            // 首轮协商完成前 ICE 可以一直处于 new，信令超时由独立计时器处理。
            guard hasNegotiated else { continue }
            switch pc.connectionState {
            case .connected: disconnected = nil
            case .failed, .closed: fail("媒体连接失败"); return
            default:
                if let disconnected {
                    if now >= disconnected { fail("媒体连接超时"); return }
                } else { disconnected = now + .seconds(30) }
            }
            if nextStats == nil { nextStats = now + .seconds(2) }
            if let next = nextStats, now >= next {
                nextStats = now + .seconds(3)
                if !pending && pc.connectionState == .connected { connected?() }
                collect(pc)
            }
        }
    }

    private func collect(_ pc: RTCPeerConnection) {
        pc.statistics { [weak self] report in
            func total(_ key: String, _ type: String = "inbound-rtp") -> Int64 {
                report.statistics.values.filter { $0.type == type }.reduce(0) {
                    $0 + (($1.values[key] as? NSNumber)?.int64Value ?? 0)
                }
            }
            let text = "↑ \(total("bytesSent", "outbound-rtp")) B   ↓ \(total("bytesReceived")) B\n解码 \(total("framesDecoded")) 帧   音频 \(total("totalSamplesReceived")) 采样"
            Task { @MainActor in self?.stats = text }
        }
    }
}

private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
