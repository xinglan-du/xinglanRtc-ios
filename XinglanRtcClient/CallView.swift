import SwiftUI
import AVFoundation
@preconcurrency import WebRTC

struct CallView: View {
    @Environment(\.scenePhase) private var scene
    @State private var model = CallViewModel()
    @FocusState private var editing: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !model.active { lobby }
                    if !model.message.isEmpty {
                        Label(model.message, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                    }
                    if let session = model.session { room(session) }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding()
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("星澜 RTC")
            .navigationBarTitleDisplayMode(model.active ? .inline : .large)
            .safeAreaInset(edge: .bottom) {
                if model.active {
                    VStack(spacing: 12) {
                        if let session = model.session, session.ready { controls(session) }
                        Button(role: .destructive) { model.leave() } label: {
                            Label("退出通话", systemImage: "phone.down.fill").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent).tint(.red)
                    }
                    .padding().background(.ultraThinMaterial)
                }
            }
            .background(LinearGradient(colors: [Color(red: 0.07, green: 0.16, blue: 0.28), .black],
                                       startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea())
        }
        .preferredColorScheme(.dark)
        .tint(.mint)
        .onChange(of: scene) { _, phase in
            if phase == .background { model.leave() }
        }
        .onDisappear { model.leave() }
    }

    private var lobby: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("加入默认房间", systemImage: "video.fill").font(.title2.bold())
            Text("加入后自动接收房间内的音视频。麦克风和相机默认关闭，切到后台将退出通话。")
                .foregroundStyle(.secondary)
            Text("WebSocket 地址").font(.subheadline.bold())
            TextField("wss://", text: $model.address)
                .focused($editing).keyboardType(.URL).textInputAutocapitalization(.never)
                .autocorrectionDisabled().font(.system(.subheadline, design: .monospaced))
                .padding(12).background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 12))
                .onSubmit { editing = false }
            Text("仅 10.240.1.121 允许使用 ws，其他主机请使用 wss。")
                .font(.footnote).foregroundStyle(.secondary)
            Button { editing = false; model.join() } label: {
                Label("加入通话", systemImage: "phone.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).foregroundStyle(.black)
        }
        .padding(18).background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20))
    }

    @ViewBuilder private func room(_ session: CallSession) -> some View {
        Text(session.phase).font(.headline).textSelection(.enabled)
        if !session.ice.isEmpty { Text(session.ice).foregroundStyle(.mint) }
        if !session.stats.isEmpty { Text(session.stats).font(.footnote.monospacedDigit()) }
        if !session.notice.isEmpty { Text(session.notice).foregroundStyle(.orange) }
        if session.ready && session.remote.isEmpty {
            Label("等待远端视频", systemImage: "video").foregroundStyle(.secondary)
        }
        ForEach(session.remote.keys.sorted(), id: \.self) { mid in
            if let track = session.remote[mid] {
                tile(track, "远端视频 · MID " + mid, mirror: false)
            }
        }
        if let track = session.preview { tile(track, "本地预览", mirror: session.mirror) }
    }

    private func tile(_ track: RTCVideoTrack, _ title: String, mirror: Bool) -> some View {
        VideoSurface(track: track)
            .scaleEffect(x: mirror ? -1 : 1, y: 1)
            .aspectRatio(16/9, contentMode: .fit)
            .background(.black)
            .overlay(alignment: .bottomLeading) {
                Text(title).font(.caption).padding(8).background(.black.opacity(0.6))
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func controls(_ session: CallSession) -> some View {
        let state = session.publication
        return LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())]) {
            Button(state.mic ? "关闭麦克风" : "开启麦克风") { Task { await session.toggle(.audio) } }
            Button(state.camera ? "关闭相机" : "开启相机") { Task { await session.toggle(.video) } }
            if state.mic { Button(state.muted ? "解除静音" : "静音") { session.mute() } }
            if state.camera { Button("翻转相机") { session.flip() } }
        }.buttonStyle(.bordered).disabled(session.asking)
    }
}

/// 轨道变更和视图销毁时均解除旧渲染器，避免重复渲染。
private struct VideoSurface: UIViewRepresentable {
    let track: RTCVideoTrack
    final class Coordinator { var track: RTCVideoTrack? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFit
        return view
    }
    func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        guard context.coordinator.track !== track else { return }
        context.coordinator.track?.remove(view)
        context.coordinator.track = track
        track.add(view)
    }
    static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
        coordinator.track = nil
    }
}
