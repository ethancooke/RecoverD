import SwiftUI
import AppKit
import AVKit
@preconcurrency import AVFoundation
import RecoverDEngine

/// Video/audio preview using AVKit. Plays directly from the source device via
/// `InMemoryAssetLoader` (AVAssetResourceLoaderDelegate) — no temp file, no disk writes.
/// Byte ranges are read on demand as AVPlayer requests them.
struct VideoPreviewView: View {
    let contentReader: FileContentReader
    let fileSize: Int64
    var audioOnly: Bool = false
    /// Lowercased container extension (e.g. "avi"), used to short-circuit formats AVFoundation
    /// can't open so we show an honest message instead of a cryptic decode error.
    var fileExtension: String = ""

    @State private var player: AVPlayer?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var assetLoader: InMemoryAssetLoader?
    @State private var still: CGImage?
    @State private var checkingFrame = false

    private static let unsupportedContainers: Set<String> = [
        "mkv", "wmv", "flv", "webm", "ogv", "vob", "asf", "rm", "rmvb"
    ]

    var body: some View {
        ZStack {
            if let player, let item = player.currentItem {
                PlayerContainerView(player: player)
                    .ignoresSafeArea()
                    .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                        if status == .failed { playbackFailed(item) }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                                    object: item).receive(on: DispatchQueue.main)) { _ in
                        playbackFailed(item)
                    }
            } else if isLoading {
                loadingView
            } else if let loadError {
                VStack(spacing: 12) {
                    if checkingFrame {
                        ProgressView("Looking for a video frame…")
                    } else if let still {
                        Image(decorative: still, scale: 1)
                            .resizable()
                            .scaledToFit()
                        Text("First recovered frame · Playback unavailable")
                            .foregroundStyle(.secondary)
                    } else {
                        errorView(loadError)
                    }
                }
                .padding()
                .task {
                    guard fileExtension.lowercased() == "avi" else { return }
                    let image = try? await contentReader.firstAVIFrame(pixels: 2048)
                    guard !Task.isCancelled else { return }
                    still = image
                    checkingFrame = false
                }
            }
        }
        .task(id: contentReader.file.id) { await setupPlayer() }
        .onDisappear { cleanup() }
    }

    private func setupPlayer() async {
        cleanup()
        isLoading = true
        loadError = nil

        if Self.unsupportedContainers.contains(fileExtension.lowercased()) {
            let fmt = fileExtension.uppercased()
            loadError = "\(fmt) files can't be previewed here — macOS media playback doesn't "
                + "support this container. You can still recover the file and open it in another "
                + "player such as VLC."
            isLoading = false
            return
        }

        let loader = InMemoryAssetLoader(contentReader: contentReader, fileExtension: fileExtension)
        assetLoader = loader
        do {
            let asset = try await loader.playableAsset()
            guard !Task.isCancelled, assetLoader === loader else { return }
            let item = AVPlayerItem(asset: asset)
            player = AVPlayer(playerItem: item)
            player?.play()
            isLoading = false
        } catch {
            guard !Task.isCancelled, assetLoader === loader else { return }
            playbackFailed()
        }
    }

    private func playbackFailed(_ item: AVPlayerItem? = nil) {
        if let item, player?.currentItem !== item { return }
        cleanup()
        isLoading = false
        if fileExtension.lowercased() == "avi" {
            checkingFrame = true
            loadError = "This AVI may be incomplete or use an unsupported codec. You can still try saving a silent Motion JPEG copy or opening the recovered file in VLC."
        } else {
            loadError = "This file may be incomplete or use an unsupported codec. Try opening the recovered file in another player such as VLC."
        }
    }

    private func cleanup() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        assetLoader = nil
        still = nil
        checkingFrame = false
    }

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.large)
            Text(audioOnly ? "Loading audio…" : "Loading video…")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: audioOnly ? "waveform.badge.exclamationmark" : "play.slash")
                .font(.system(size: 48))
                .foregroundStyle(.orange)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// NSViewRepresentable wrapper for AVKit's AVPlayerView (macOS).
private struct PlayerContainerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.player = player
    }
}
