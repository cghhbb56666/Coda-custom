import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import AVFoundation
import UIKit
#endif

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var lyricCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    /// The current track's real title, album title and artist, and the
    /// lyric line standing in for the title on the lock screen while one
    /// is being sung.
    private var songTitle = ""
    private var albumTitle = ""
    private var artistName = ""
    private var lyricLine: String?
    #if os(iOS)
    // Lock-screen animated artwork (Meowlody, iOS 26).
    private var dynamicArtworkTask: Task<Void, Never>?
    private var dynamicArtworkGeneration = 0
    private var currentArtworkKey: String?
    private var currentArtworkTrack: Track?
    private var mountedArtworkIDs: [String: String] = [:]
    private var artworkSettingsCancellable: AnyCancellable?
    #endif

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        lyricCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)

        // Lock-screen lyrics, the simple form: the title line carries the
        // lyric line currently being sung. The hops through a fresh task
        // let the published values land first.
        player.lyricsCursor.$activeIndex
            .sink { [weak self] _ in Task { @MainActor in self?.refreshLyricLine() } }
            .store(in: &lyricCancellables)
        player.$lyrics
            .sink { [weak self] _ in Task { @MainActor in self?.refreshLyricLine() } }
            .store(in: &lyricCancellables)
        #if os(iOS)
        let settings = SettingsManager.shared
        artworkSettingsCancellable = Publishers.MergeMany(
            settings.$motionCoverEnabled.dropFirst().map { _ in () },
            settings.$lockPosterEnabled.dropFirst().map { _ in () }
        )
        .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
        .sink { [weak self] _ in
            Task { @MainActor in self?.reapplyDynamicArtwork() }
        }
        #endif
    }

    /// Points the Now Playing title line at the active lyric line, with
    /// the song and artist moving to the artist line; without an active
    /// line everything shows the real metadata again. The title line is
    /// the one the lock screen always renders on top.
    private func refreshLyricLine() {
        guard !info.isEmpty else { return }
        var text: String?
        if let player, let lyrics = player.lyrics,
           let index = player.lyricsCursor.activeIndex {
            // The cursor indexes the synchronized timeline when there is one.
            let line = lyrics.timeline.flatMap { $0.indices.contains(index) ? $0[index].text : nil }
                ?? (lyrics.lines.indices.contains(index) ? lyrics.lines[index].text : nil)
            let trimmed = line?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty { text = trimmed }
        }
        guard text != lyricLine else { return }
        lyricLine = text
        if let text {
            info[MPMediaItemPropertyTitle] = text
            info[MPMediaItemPropertyArtist] = "\(songTitle) · \(artistName)"
        } else {
            info[MPMediaItemPropertyTitle] = songTitle
            info[MPMediaItemPropertyArtist] = artistName
        }
        info[MPMediaItemPropertyAlbumTitle] = albumTitle
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        #if os(iOS)
        let artworkKey = MotionCoverStore.artworkKey(track)
        if artworkKey != currentArtworkKey {
            currentArtworkKey = artworkKey
            dynamicArtworkGeneration += 1
            dynamicArtworkTask?.cancel()
            mountedArtworkIDs = [:]
        }
        currentArtworkTrack = track
        #endif
        songTitle = track.name
        albumTitle = track.album.name
        artistName = track.artistNames
        lyricLine = nil
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        refreshLikeState()
        refreshLyricLine()

        artworkTask?.cancel()
        #if os(iOS)
        startDynamicArtwork(for: track)
        #endif
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        artworkTask?.cancel()
        #if os(iOS)
        dynamicArtworkTask?.cancel()
        dynamicArtworkTask = nil
        dynamicArtworkGeneration += 1
        currentArtworkKey = nil
        currentArtworkTrack = nil
        mountedArtworkIDs = [:]
        CoverWorkGate.cancelCurrent()
        #endif
        artworkTask = nil
        songTitle = ""
        albumTitle = ""
        artistName = ""
        lyricLine = nil
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}

#if os(iOS)
// MARK: - Lock-screen animated artwork (Meowlody, iOS 26)
//
// Priority Apple Music -> NetEase -> QQ -> static cover, the same chain
// as the player page. Exactly one animated key is mounted, chosen by
// the 锁屏大海报 switch: on = 3:4 tall (lock screen auto-fullscreen
// poster), off = 1:1 square (small-cover presentation). Aspect must
// match the key; anything else is converted once to a cached file with
// the complete frame fitted over a blurred fill of itself, never
// cropped or stretched. Low-quality square official covers are
// refused. Any failure leaves the static cover and never touches
// playback or audio quality.
extension NowPlayingManager {
    private func publishInfo() {
        guard !info.isEmpty else { return }
        if let player {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.livePlaybackTime
            info[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying ? 1.0 : 0.0
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if let player {
            MPNowPlayingInfoCenter.default().playbackState = player.isPlaying ? .playing : .paused
        }
    }

    private func reapplyDynamicArtwork() {
        guard let track = currentArtworkTrack else { return }
        dynamicArtworkGeneration += 1
        if !SettingsManager.shared.motionCoverEnabled {
            dynamicArtworkTask?.cancel()
            clearAnimatedArtwork()
            return
        }
        if !SettingsManager.shared.lockPosterEnabled {
            removeTallAnimatedArtwork()
        }
        startDynamicArtwork(for: track)
    }

    private func startDynamicArtwork(for track: Track) {
        guard #available(iOS 26, *) else { return }
        guard SettingsManager.shared.motionCoverEnabled else {
            clearAnimatedArtwork()
            return
        }
        let generation = dynamicArtworkGeneration
        let key = MotionCoverStore.artworkKey(track)
        dynamicArtworkTask?.cancel()
        dynamicArtworkTask = Task { [weak self] in
            await self?.applyDynamicArtwork(for: track, key: key, generation: generation)
        }
    }

    private func applyDynamicArtwork(for track: Track, key: String, generation: Int) async {
        guard #available(iOS 26, *) else { return }
        func stillCurrent() -> Bool {
            generation == dynamicArtworkGeneration && key == currentArtworkKey && !Task.isCancelled
        }
        guard stillCurrent() else { return }
        let token = CoverWorkGate.noteTrack(key: key)
        // Cache first: mount at once, no settle wait.
        if let cached = MotionCoverStore.shared.cached(for: track) {
            if await setAnimatedArtwork(video: cached, source: "motion", key: key, generation: generation) { return }
        } else if let cached = OfficialDynamicCoverStore.shared.cached(for: track) {
            if await setAnimatedArtwork(video: cached, source: "official", key: key, generation: generation) { return }
        }
        guard await CoverWorkGate.waitUntilSettled(token) else { return }
        guard stillCurrent() else { return }
        if let url = await MotionCoverStore.shared.video(for: track, token: token) {
            guard stillCurrent() else { return }
            if await setAnimatedArtwork(video: url, source: "motion", key: key, generation: generation) { return }
        }
        guard stillCurrent(), !token.isCancelled else { return }
        if let url = await OfficialDynamicCoverStore.shared.video(for: track, token: token) {
            guard stillCurrent() else { return }
            _ = await setAnimatedArtwork(video: url, source: "official", key: key, generation: generation)
        }
    }

    private func clearAnimatedArtwork() {
        guard #available(iOS 26, *) else { return }
        let tallKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
        let squareKey = MPNowPlayingInfoProperty1x1AnimatedArtwork
        guard info[tallKey] != nil || info[squareKey] != nil else {
            mountedArtworkIDs = [:]
            return
        }
        info[tallKey] = nil
        info[squareKey] = nil
        mountedArtworkIDs = [:]
        publishInfo()
    }

    private func removeTallAnimatedArtwork() {
        guard #available(iOS 26, *) else { return }
        let tallKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
        guard info[tallKey] != nil else {
            mountedArtworkIDs[tallKey] = nil
            return
        }
        info[tallKey] = nil
        mountedArtworkIDs[tallKey] = nil
        publishInfo()
    }

    @discardableResult
    private func setAnimatedArtwork(video: URL, source: String, key: String, generation: Int) async -> Bool {
        guard #available(iOS 26, *) else { return false }
        func stillCurrent() -> Bool {
            generation == dynamicArtworkGeneration && key == currentArtworkKey && !Task.isCancelled
        }
        guard stillCurrent() else { return false }
        let posterEnabled = SettingsManager.shared.lockPosterEnabled
        let supported = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        let tallKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
        let squareKey = MPNowPlayingInfoProperty1x1AnimatedArtwork
        guard supported.contains(tallKey) || supported.contains(squareKey) else { return false }
        if !posterEnabled, !supported.contains(squareKey) {
            removeTallAnimatedArtwork()
            return false
        }
        guard let probe = await Self.probeAsset(video) else { return false }
        guard stillCurrent() else { return false }
        let ratio = probe.ratio
        // Low-quality square official dynamic is worse than static.
        if abs(ratio - 1) <= 0.06 {
            let minSide = min(probe.width, probe.height)
            if probe.bitrate < 700_000 || minSide < 600 { return false }
        }

        func mountVariant(_ variantKey: String, targetSize: CGSize, nativeRatio: Double) async -> Bool {
            let oppositeKey = variantKey == tallKey ? squareKey : tallKey
            let url: URL
            if abs(ratio - nativeRatio) <= 0.02 {
                url = video
            } else if let converted = await Self.convertedVersion(of: video, targetSize: targetSize) {
                url = converted
            } else {
                return false
            }
            guard stillCurrent() else { return false }
            guard let finalProbe = await Self.probeAsset(url),
                  abs(finalProbe.ratio - nativeRatio) <= 0.02 else {
                if url != video { try? FileManager.default.removeItem(at: url) }
                return false
            }
            let artworkID = Self.artworkID(key: key, source: source, targetSize: targetSize,
                                           identity: Self.fileIdentity(url))
            if mountedArtworkIDs[variantKey] == artworkID {
                if info[oppositeKey] != nil {
                    info[oppositeKey] = nil
                    mountedArtworkIDs[oppositeKey] = nil
                    publishInfo()
                }
                return true
            }
            guard let preview = await Self.previewImage(for: url, targetSize: targetSize) else { return false }
            guard stillCurrent() else { return false }
            guard let staged = Self.stageArtworkFile(url, artworkID: artworkID) else { return false }
            guard stillCurrent() else { return false }
            info[variantKey] = MPMediaItemAnimatedArtwork(
                artworkID: artworkID,
                previewImageRequestHandler: { _ in preview },
                videoAssetFileURLRequestHandler: { _ in staged }
            )
            info[oppositeKey] = nil
            mountedArtworkIDs[oppositeKey] = nil
            mountedArtworkIDs[variantKey] = artworkID
            publishInfo()
            return true
        }

        if posterEnabled, supported.contains(tallKey) {
            return await mountVariant(tallKey, targetSize: CGSize(width: 720, height: 960), nativeRatio: 0.75)
        }
        return await mountVariant(squareKey, targetSize: CGSize(width: 720, height: 720), nativeRatio: 1)
    }

    private struct AssetProbe {
        let duration: TimeInterval
        let width: Int
        let height: Int
        let bitrate: Double
        var ratio: Double { height > 0 ? Double(width) / Double(height) : 0 }
    }

    private static func probeAsset(_ url: URL) async -> AssetProbe? {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard bytes >= 10_000 else { return nil }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration),
              duration.seconds > 0.2,
              let size = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform)
        else { return nil }
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        guard rect.width.isFinite, rect.height.isFinite,
              abs(rect.width) <= 20_000, abs(rect.height) <= 20_000 else { return nil }
        let width = Int(abs(rect.width).rounded())
        let height = Int(abs(rect.height).rounded())
        guard width > 0, height > 0 else { return nil }
        let trackRate = Double((try? await track.load(.estimatedDataRate)) ?? 0)
        let fileRate = duration.seconds > 0 ? Double(bytes) * 8 / duration.seconds : 0
        return AssetProbe(duration: duration.seconds, width: width, height: height,
                          bitrate: trackRate > 0 ? trackRate : fileRate)
    }

    private static func artworkID(key: String, source: String, targetSize: CGSize, identity: String) -> String {
        let material = "\(key)|\(source)|\(Int(targetSize.width))x\(Int(targetSize.height))|\(identity)"
        var hash: UInt64 = 1469598103934665603
        for byte in material.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return "coda-\(String(hash, radix: 16))"
    }

    private static func fileIdentity(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "\(url.path)|\(values?.fileSize ?? 0)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
    }

    private static func stageArtworkFile(_ url: URL, artworkID: String) -> URL? {
        let directory = CodaPaths.applicationSupport
            .appendingPathComponent("now-playing-artwork", isDirectory: true)
        let staged = directory.appendingPathComponent("\(artworkID).mp4")
        let manager = FileManager.default
        let sourceBytes = (try? manager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
        let stagedBytes = (try? manager.attributesOfItem(atPath: staged.path)[.size] as? NSNumber)?.int64Value ?? -2
        if sourceBytes != stagedBytes {
            try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? manager.removeItem(at: staged)
            do {
                try manager.linkItem(at: url, to: staged)
            } catch {
                do { try manager.copyItem(at: url, to: staged) } catch { return nil }
            }
        }
        if let files = try? manager.contentsOfDirectory(at: directory,
                                                        includingPropertiesForKeys: [.contentModificationDateKey]) {
            let dated = files.sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return a > b
            }
            for (index, file) in dated.enumerated() where index >= 3 && file != staged {
                try? manager.removeItem(at: file)
            }
        }
        return staged
    }

    private static func convertedVersion(of url: URL, targetSize: CGSize) async -> URL? {
        let identity = fileIdentity(url) + "|\(Int(targetSize.width))x\(Int(targetSize.height))"
        var hash: UInt64 = 1469598103934665603
        for byte in identity.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("artwork-v4", isDirectory: true)
        let output = directory.appendingPathComponent(
            "artwork-v4-\(Int(targetSize.width))x\(Int(targetSize.height))-\(String(hash, radix: 16)).mp4")
        if FileManager.default.fileExists(atPath: output.path) { return output }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration),
              duration.seconds > 0 else { return nil }
        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        do {
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
        } catch { return nil }
        let videoComposition = AVMutableVideoComposition(asset: composition) { request in
            let source = request.sourceImage
            let extent = source.extent
            guard extent.width > 0, extent.height > 0,
                  extent.width.isFinite, extent.height.isFinite else {
                request.finish(with: source.cropped(to: CGRect(origin: .zero, size: targetSize)), context: nil)
                return
            }
            let frame = source.transformed(by: CGAffineTransform(
                translationX: -extent.origin.x, y: -extent.origin.y))
            func placed(scale: CGFloat) -> CIImage {
                frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale)
                    .concatenating(CGAffineTransform(
                        translationX: (targetSize.width - extent.width * scale) / 2,
                        y: (targetSize.height - extent.height * scale) / 2)))
            }
            let canvas = CGRect(origin: .zero, size: targetSize)
            let fillScale = max(targetSize.width / extent.width, targetSize.height / extent.height)
            let background = placed(scale: fillScale)
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 24)
                .applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: -0.28,
                    kCIInputSaturationKey: 0.82,
                ])
                .cropped(to: canvas)
            let fitScale = min(targetSize.width / extent.width, targetSize.height / extent.height)
            let foreground = placed(scale: fitScale)
            request.finish(with: foreground.composited(over: background).cropped(to: canvas), context: nil)
        }
        videoComposition.renderSize = targetSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        guard let exporter = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetHighestQuality) else { return nil }
        exporter.videoComposition = videoComposition
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(output.lastPathComponent).tmp.mp4")
        try? FileManager.default.removeItem(at: temporary)
        exporter.outputURL = temporary
        exporter.outputFileType = .mp4
        await withCheckedContinuation { continuation in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed else {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
        do {
            try FileManager.default.moveItem(at: temporary, to: output)
            return output
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
    }

    private static func previewImage(for url: URL, targetSize: CGSize) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 960)
        guard let cgImage = try? await generator.image(at: .zero).image else { return nil }
        let preview = UIImage(cgImage: cgImage)
        let ratio = preview.size.height > 0 ? Double(preview.size.width / preview.size.height) : 0
        let targetRatio = Double(targetSize.width / targetSize.height)
        guard abs(ratio - targetRatio) <= 0.06 else { return nil }
        return preview
    }
}
#endif
