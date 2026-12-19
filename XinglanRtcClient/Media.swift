import AVFoundation
@preconcurrency import WebRTC

@MainActor
final class Media {
    static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    private var audio: RTCAudioTrack?
    private(set) var video: RTCVideoTrack?
    private var capturer: RTCCameraVideoCapturer?
    private(set) var front = true
    private var audioID: String?
    private var videoID: String?
    private var closed = false

    func close() {
        closed = true
        audio?.isEnabled = false
        video?.isEnabled = false
        capturer?.stopCapture(completionHandler: {})
        capturer = nil
        video = nil
        audio = nil
    }

    func enable(mic: Bool, camera: Bool) {
        audio?.isEnabled = mic
        video?.isEnabled = camera
    }

    func start(front: Bool) async throws {
        guard let device = RTCCameraVideoCapturer.captureDevices().first(where: {
            $0.position == (front ? .front : .back)
        }) else { throw CallError("相机不可用") }
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        func distance(_ format: AVCaptureDevice.Format) -> Int32 {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return abs(size.width - 1280) + abs(size.height - 720)
        }
        guard let format = formats.min(by: { distance($0) < distance($1) }),
              let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate })
        else { throw CallError("相机格式不可用") }
        if capturer == nil {
            let source = Self.factory.videoSource()
            capturer = RTCCameraVideoCapturer(delegate: source)
            video = Self.factory.videoTrack(with: source, trackId: UUID().uuidString)
        }
        guard let capturer else { throw CancellationError() }
        try await capturer.startCapture(with: device, format: format, fps: min(30, Int(range.maxFrameRate)))
        guard !closed else { throw CancellationError() }
        self.front = front
    }

    // 复用发送端，关闭时保留 inactive 的媒体段，避免反复开关增加 MID。
    private func bind(_ track: RTCMediaStreamTrack?, id: String?, pc: RTCPeerConnection) throws -> String? {
        if let existing = pc.transceivers.first(where: { !$0.isStopped && $0.sender.senderId == id }) {
            existing.sender.track = track
            var error: NSError?
            existing.setDirection(track == nil ? .inactive : .sendOnly, error: &error)
            if let error { throw error }
            return id
        }
        guard let track else { return nil }
        let options = RTCRtpTransceiverInit()
        options.direction = .sendOnly
        guard let added = pc.addTransceiver(with: track, init: options) else { throw CallError("添加轨道失败") }
        return added.sender.senderId
    }

    func update(pc: RTCPeerConnection, mic: Bool, muted: Bool, camera: Bool, retry: Bool) async throws -> Bool {
        let changeAudio = mic != (audio != nil)
        let changeVideo = camera != (video != nil)
        if changeAudio || retry {
            if mic && audio == nil {
                let source = Self.factory.audioSource(with: nil)
                audio = Self.factory.audioTrack(with: source, trackId: UUID().uuidString)
            }
            audio?.isEnabled = mic && !muted
            audioID = try bind(mic ? audio : nil, id: audioID, pc: pc)
            if !mic { audio = nil }
        }
        if changeVideo || retry {
            if camera && video == nil {
                do { try await start(front: true) }
                catch {
                    video = nil
                    await capturer?.stopCapture()
                    capturer = nil
                    throw CallError("相机不可用")
                }
            }
            videoID = try bind(camera ? video : nil, id: videoID, pc: pc)
            if !camera {
                await capturer?.stopCapture()
                capturer = nil
                video = nil
            }
        }
        return changeAudio || changeVideo || retry
    }

    func sync(_ pc: RTCPeerConnection, sdp: String) -> ([String: RTCVideoTrack], Bool) {
        var active = Set<String>()
        var mid: String?
        var hasSource = false
        for line in sdp.split(whereSeparator: { $0.isNewline }) {
            if line.hasPrefix("m=") { mid = nil; hasSource = false }
            if line.hasPrefix("a=mid:") { mid = String(line.dropFirst(6)) }
            if line.hasPrefix("a=msid:") || line.hasPrefix("a=ssrc:") { hasSource = true }
            if hasSource, let mid { active.insert(mid) }
        }
        var result = [String: RTCVideoTrack]()
        var rejected = false
        for item in pc.transceivers {
            var direction = RTCRtpTransceiverDirection.inactive
            _ = item.currentDirection(&direction)
            if item.direction == .sendOnly, item.sender.senderId == audioID || item.sender.senderId == videoID,
               direction != .sendOnly && direction != .sendRecv { rejected = true }
            guard let mid = item.mid as String?, let track = item.receiver.track else { continue }
            let live = (direction == .recvOnly || direction == .sendRecv) && active.contains(mid) && track.readyState == .live
            track.isEnabled = live
            if live, let video = track as? RTCVideoTrack { result[mid] = video }
        }
        return (result, rejected)
    }
}
