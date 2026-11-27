import SwiftUI
import AVKit
import UIKit

@MainActor
final class PlaybackModel: NSObject, ObservableObject {
    let item: LiveItem
    let player = AVPlayer()
    @Published var error: String?
    @Published var buffering = true
    @Published var pipActive = false
    @Published var isReady = false
    @Published var playbackStarted = false
    @Published private(set) var stripchatAudioOffsetMS = 0
    var ready: (() -> Void)?
    private var statusObservation: NSKeyValueObservation?
    private var timeObservation: NSKeyValueObservation?
    private var bufferObservation: NSKeyValueObservation?
    private var failureObserver: NSObjectProtocol?
    private var didRecord = false
    private var playTask: Task<Void, Never>?
    private var connectionTimeout: Task<Void, Never>?
    private var tunnel: PlaybackTunnel?
    private var attemptFailed = false
    private var attemptError = ""
    private var wantsPlay = false
    private var holdPlayback = false
    private var systemFullScreen = false
    private var lastResume = Date.distantPast

    init(item: LiveItem) { self.item = item; super.init() }

    func screenDidAppear() {
        if !wantsPlay { start() }
    }

    func screenDidDisappear() {
        if !systemFullScreen { stop() }
    }

    func setSystemFullScreen(_ active: Bool) {
        systemFullScreen = active
    }

    func restorePlaybackAfterFullScreen(_ wasPlaying: Bool) {
        guard wasPlaying, wantsPlay, !holdPlayback, player.currentItem != nil else { return }
        if player.timeControlStatus == .paused { player.play() }
    }

    var supportsStripchatAudioAdjustment: Bool { playbackCandidates.contains { $0.kind == .stripchat } }

    func setStripchatAudioOffset(_ milliseconds: Int) {
        let offset = max(-1000, min(1000, milliseconds))
        guard offset != stripchatAudioOffsetMS else { return }
        stripchatAudioOffsetMS = offset
        start()
    }

    func start() {
        playTask?.cancel()
        connectionTimeout?.cancel()
        tunnel?.stop()
        tunnel = nil
        clearObservations()
        player.pause()
        player.replaceCurrentItem(with: nil)
        wantsPlay = true
        holdPlayback = false
        playbackStarted = false
        lastResume = .distantPast
        error = nil; buffering = true; isReady = false; attemptFailed = false
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { /* Player status reports playback failures; an audio-session warning needn't stop video. */ }
        playTask = Task { await self.playCurrent() }
        connectionTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(35)) }
            catch { return }
            guard let self, !self.playbackStarted, self.error == nil else { return }
            self.stop()
            self.buffering = false
            self.error = "直播源连接超时，请重新连接。"
        }
    }

    func stop() {
        wantsPlay = false
        playTask?.cancel()
        playTask = nil
        connectionTimeout?.cancel()
        connectionTimeout = nil
        tunnel?.stop()
        tunnel = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        clearObservations()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func holdForBackground() {
        holdPlayback = true
        player.pause()
    }

    func resumeAfterBackground() {
        holdPlayback = false
        resumeIfNeeded()
    }

    private func playCurrent() async {
        let candidates = playbackCandidates
        if candidates.isEmpty {
            begin(item.url, headers: item.headers)
            if await waitUntilReady() || Task.isCancelled { return }
            error = attemptError.isEmpty ? "此直播源暂时无法播放。" : attemptError
            buffering = false
            return
        }
        var last = "此直播源暂时无法播放。"
        var serverFailure: String?
        for group in Self.grouped(candidates) {
            if Task.isCancelled { return }
            buffering = true
            let tunnel = PlaybackTunnel(stripchatAudioOffsetMS: stripchatAudioOffsetMS)
            self.tunnel?.stop()
            self.tunnel = tunnel
            do {
                let local = try await tunnel.open(group, headers: item.headers ?? [:])
                if Task.isCancelled { tunnel.stop(); return }
                begin(local, headers: nil)
                if await waitUntilReady() || Task.isCancelled { return }
                last = attemptError.isEmpty ? last : attemptError
            } catch is CancellationError {
                tunnel.stop(); return
            } catch let tunnelError as TunnelError {
                if case .notPlaylist = tunnelError, group.first?.kind != .stripchat {
                    tunnel.stop()
                    for candidate in group {
                        begin(candidate.url, headers: item.headers)
                        if await waitUntilReady() || Task.isCancelled { return }
                        last = attemptError.isEmpty ? tunnelError.localizedDescription : attemptError
                    }
                } else {
                    last = tunnelError.localizedDescription
                    if case .unavailable(let status) = tunnelError, status > 0, serverFailure == nil {
                        serverFailure = last
                    }
                }
            } catch let transport as URLError where [
                .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid
            ].contains(transport.code) {
                last = "无法与直播线路建立安全连接。"
            } catch let playbackError {
                last = playbackError.localizedDescription
            }
            tunnel.stop()
        }
        if !Task.isCancelled {
            self.error = serverFailure ?? last
            buffering = false
        }
    }

    private var playbackCandidates: [StreamCandidate] {
        if let streams = item.streams, !streams.isEmpty { return streams }
        if let kind = StreamKind.classify(item.url) { return [StreamCandidate(url: item.url, kind: kind)] }
        return []
    }

    /// Consecutive HLS addresses are opened together so the sharper playlist can win. FLV stays a later fallback.
    private static func grouped(_ candidates: [StreamCandidate]) -> [[StreamCandidate]] {
        if candidates.count > 1, candidates.allSatisfy({ $0.kind == .stripchat }) {
            // Compare CDN quality first. Keep individual routes for a player-level
            // retry if the selected playlist loads but its video segments fail.
            return [candidates] + candidates.map { [$0] }
        }
        var groups: [[StreamCandidate]] = []
        var hls: [StreamCandidate] = []
        for candidate in candidates {
            if candidate.kind == .hls || candidate.kind == .hevcTransportHLS { hls.append(candidate) }
            else {
                if !hls.isEmpty { groups.append(hls); hls = [] }
                groups.append([candidate])
            }
        }
        if !hls.isEmpty { groups.append(hls) }
        return groups
    }

    private func begin(_ url: URL, headers: [String: String]?) {
        clearObservations()
        attemptFailed = false
        attemptError = ""
        isReady = false
        playbackStarted = false
        lastResume = .distantPast
        buffering = true
        let asset = AVURLAsset(url: url, options: headers.map { ["AVURLAssetHTTPHeaderFieldsKey": $0] } ?? [:])
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = 2
        player.automaticallyWaitsToMinimizeStalling = true
        player.replaceCurrentItem(with: playerItem)
        statusObservation = playerItem.observe(\.status, options: [.initial, .new]) { [weak self] value, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === value else { return }
                switch value.status {
                case .readyToPlay:
                    self.isReady = true
                    self.resumeIfNeeded()
                    if !self.didRecord { self.didRecord = true; self.ready?() }
                case .failed:
                    self.attemptFailed = true
                    self.attemptError = self.tunnel?.failureDescription ?? value.error?.localizedDescription ?? "此直播源暂时无法播放。"
                    self.buffering = false
                    if self.playbackStarted { self.error = self.attemptError }
                default: break
                }
            }
        }
        timeObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch player.timeControlStatus {
                case .playing:
                    self.playbackStarted = true
                    self.connectionTimeout?.cancel()
                    self.buffering = false
                case .waitingToPlayAtSpecifiedRate:
                    self.buffering = true
                case .paused:
                    self.buffering = !self.wantsPlay || self.playbackStarted ? false : self.buffering
                    self.resumeIfNeeded()
                default:
                    break
                }
            }
        }
        bufferObservation = playerItem.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
            guard item.isPlaybackLikelyToKeepUp else { return }
            Task { @MainActor [weak self] in self?.resumeIfNeeded() }
        }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: playerItem, queue: .main) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.attemptFailed = true
                self.attemptError = self.tunnel?.failureDescription ?? (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription ?? "播放中断，请重试。"
                self.buffering = false
                if self.playbackStarted { self.error = self.attemptError }
            }
        }
        resumeIfNeeded()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            self.resumeIfNeeded()
        }
    }

    /// The system player draws a center play button and drops the rate back to zero while the first buffer is empty.
    /// Keep requesting playback until the first frame, then leave pause and resume to the viewer.
    private func resumeIfNeeded() {
        guard wantsPlay, !holdPlayback, !playbackStarted, !attemptFailed else { return }
        let now = Date()
        guard now.timeIntervalSince(lastResume) > 0.35 else { return }
        lastResume = now
        player.automaticallyWaitsToMinimizeStalling = true
        if player.currentItem?.isPlaybackLikelyToKeepUp == true {
            player.playImmediately(atRate: 1)
        } else {
            player.play()
        }
    }

    private func waitUntilReady() async -> Bool {
        let deadline = Date().addingTimeInterval(18)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if attemptFailed { return false }
            if isReady && playbackStarted { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return isReady && playbackStarted
    }

    private func clearObservations() {
        statusObservation?.invalidate(); statusObservation = nil
        timeObservation?.invalidate(); timeObservation = nil
        bufferObservation?.invalidate(); bufferObservation = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        failureObserver = nil
    }
}

private struct NativePlayer: UIViewControllerRepresentable {
    let model: PlaybackModel

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = model.player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    @MainActor
    class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        let model: PlaybackModel
        init(model: PlaybackModel) { self.model = model }
        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            let wasPlaying = model.player.timeControlStatus != .paused
            model.setSystemFullScreen(true)
            coordinator.animate(alongsideTransition: nil) { [model] context in
                if context.isCancelled { model.setSystemFullScreen(false) }
                model.restorePlaybackAfterFullScreen(wasPlaying)
            }
        }
        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            let wasPlaying = model.player.timeControlStatus != .paused
            coordinator.animate(alongsideTransition: nil) { [model] context in
                if !context.isCancelled { model.setSystemFullScreen(false) }
                model.restorePlaybackAfterFullScreen(wasPlaying)
            }
        }
        func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            Task { @MainActor [weak model] in model?.pipActive = true }
        }
        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            Task { @MainActor [weak model] in model?.pipActive = false }
        }
        func playerViewController(_ playerViewController: AVPlayerViewController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) { completionHandler(true) }
    }
}

struct PlayerScreen: View {
    let item: LiveItem
    let onReconnect: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var library: LibraryStore
    @StateObject private var model: PlaybackModel
    @State private var fullScreen = false
    @State private var audioSync = false

    init(item: LiveItem, onReconnect: (() -> Void)? = nil) {
        self.item = item; self.onReconnect = onReconnect
        _model = StateObject(wrappedValue: PlaybackModel(item: item))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            NativePlayer(model: model).ignoresSafeArea(fullScreen ? .all : .container, edges: fullScreen ? .all : .bottom)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("视频播放器")
                .accessibilityValue(model.isReady ? "已就绪" : "连接中")
                .accessibilityIdentifier("nativePlayer")
            if !model.playbackStarted, model.error == nil {
                VStack(spacing: 12) { ProgressView().tint(.white); Text("正在连接直播源…").font(.caption).foregroundStyle(.white.opacity(0.7)) }
                    .padding(22).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 18)).allowsHitTesting(false)
            }
            if let error = model.error {
                VStack(spacing: 16) {
                    QuietEmpty(symbol: "play.slash", title: "暂时无法播放", detail: error)
                    Button("重新连接") {
                        if let onReconnect { model.stop(); onReconnect() }
                        else { model.start() }
                    }.buttonStyle(.borderedProminent).foregroundStyle(Theme.background)
                    Button("在 Safari 中打开") { UIApplication.shared.open(item.url) }.buttonStyle(.bordered)
                    Text("直播地址可能已过期，或需要网站登录、特殊播放器。可以返回平台网页继续观看。")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24)
                }.frame(maxWidth: 520).frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.background)
            }
        }
        .overlay(alignment: .topTrailing) {
            if fullScreen {
                Button("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left") { fullScreen = false }
                    .labelStyle(.iconOnly).font(.headline).foregroundStyle(.white)
                    .frame(width: 48, height: 48).background(.black.opacity(0.65), in: Circle())
                    .padding(12).accessibilityIdentifier("exitPlayerFullscreen")
            }
        }
        .navigationTitle(item.name).navigationBarTitleDisplayMode(.inline)
        .toolbar(fullScreen ? .hidden : .visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("关闭", systemImage: "xmark") { model.stop(); dismiss() }.labelStyle(.iconOnly).accessibilityLabel("关闭播放")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("全屏", systemImage: "arrow.up.left.and.arrow.down.right") { fullScreen = true }
                    .labelStyle(.iconOnly).accessibilityIdentifier("playerFullscreen")
                    .disabled(!model.isReady || model.error != nil)
                Button { library.toggleFavorite(item) } label: { Image(systemName: library.isFavorite(item) ? "heart.fill" : "heart") }.accessibilityLabel("收藏视频")
                if model.supportsStripchatAudioAdjustment {
                    Menu("更多", systemImage: "ellipsis.circle") {
                        Button("音画同步", systemImage: "waveform") { audioSync = true }
                        ShareLink(item: item.url)
                    }.labelStyle(.iconOnly)
                } else {
                    ShareLink(item: item.url)
                }
            }
        }
        .confirmationDialog("音画同步", isPresented: $audioSync, titleVisibility: .visible) {
            Button("声音提前 250 毫秒") { model.setStripchatAudioOffset(model.stripchatAudioOffsetMS - 250) }
            Button("声音延后 250 毫秒") { model.setStripchatAudioOffset(model.stripchatAudioOffsetMS + 250) }
            Button("恢复默认") { model.setStripchatAudioOffset(0) }
        } message: {
            Text("当前声音偏移 \(model.stripchatAudioOffsetMS) 毫秒。调整后会重新连接直播。")
        }
        .onAppear { model.ready = { library.record(item) }; model.screenDidAppear() }
        .onDisappear { model.screenDidDisappear() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, !library.backgroundAudio, !model.pipActive { model.holdForBackground() }
            else if phase == .active { model.resumeAfterBackground() }
        }
    }
}
