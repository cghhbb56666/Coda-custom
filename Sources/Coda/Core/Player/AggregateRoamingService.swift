import Combine
import Foundation

/// Per-platform roaming channel choice for Cross-Platform Aggregate Roaming ("聚合漫游").
enum PlatformRoamingMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "auto"
    case personalFM = "personalFM"
    case daily = "daily"
    case discovery = "discovery"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "智能漫游（推荐）"
        case .personalFM: return "私人 FM / 漫游电台"
        case .daily: return "每日推荐池"
        case .discovery: return "猜你喜欢 / 热门精选"
        }
    }

    var shortTitle: String {
        switch self {
        case .auto: return "智能"
        case .personalFM: return "私人FM"
        case .daily: return "日推"
        case .discovery: return "猜你喜欢"
        }
    }
}

/// Cross-Platform Aggregate Roaming Radio ("聚合漫游"):
/// Combines personalized recommendation & roaming feeds across all user-selected signed-in
/// platforms (NetEase, QQ, KuGou, Qishui, etc.), deduplicates identical songs across platforms,
/// interleaves platforms evenly, and plays them as an endless radio queue. Each platform
/// contributes several pools at once in smart mode (personal FM / 心动， daily songs,
/// discovery shelves, 专属好歌， radar playlists); the banner names the pools that
/// actually contributed. The queue refills itself before it runs dry, avoiding
/// everything already played in the session.
@MainActor
final class AggregateRoamingService: ObservableObject {
    static let shared = AggregateRoamingService()

    @Published private(set) var isLoading = false
    @Published private(set) var isActiveSession = false
    @Published private(set) var lastError: String?
    @Published private(set) var activeProviders: [MusicProvider] = []
    @Published private(set) var totalTracksQueued = 0
    /// Pools that contributed to the latest batch, e.g. 「网易云·私人漫游」.
    @Published private(set) var activeSourceLabels: [String] = []

    private var seenTrackSignatures: Set<String> = []
    private var queueObservation: AnyCancellable?
    /// Refill once this few tracks are left ahead.
    private static let refillThreshold = 10
    /// Session memory cap; past it only the current queue stays excluded.
    private static let seenCap = 800

    private init() {
        // The queue running low refills the session; playing something else
        // ends it. Published values arrive before they are stored, hence the
        // main-queue hop and the debounce.
        let player = PlayerService.shared
        queueObservation = Publishers.CombineLatest(player.$currentIndex, player.$queue)
            .map { _ in () }
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                MainActor.assumeIsolated { self?.queueChanged() }
            }
    }

    private func queueChanged() {
        guard isActiveSession, !isLoading else { return }
        let player = PlayerService.shared
        // The session owns the queue while most of it is still session songs;
        // a play-next insert or two does not end it, a new list does.
        let queued = player.activeQueue
        if queued.isEmpty, player.currentTrack == nil {
            isActiveSession = false
            return
        }
        if !queued.isEmpty {
            let ours = queued.filter { seenTrackSignatures.contains(Self.normalizedSignature(for: $0)) }.count
            if ours * 2 < queued.count {
                isActiveSession = false
                return
            }
        }
        guard player.remainingInQueue <= Self.refillThreshold, player.currentTrack != nil else { return }
        Task { await appendMore(to: player, silent: true) }
    }

    /// Pure cross-platform round-robin interleaver & deduplicator (unit-tested).
    nonisolated static func interleaveAndDeduplicate(
        buckets: [[Track]],
        excludingIDs: Set<Int> = [],
        excludingSignatures: Set<String> = [],
        limit: Int = 60
    ) -> [Track] {
        guard !buckets.isEmpty, limit > 0 else { return [] }
        var seenIDs = excludingIDs
        var seenSigs = excludingSignatures
        var result: [Track] = []
        let maxCount = buckets.map(\.count).max() ?? 0
        for row in 0..<maxCount {
            for bucket in buckets where row < bucket.count {
                let track = bucket[row]
                let sig = normalizedSignature(for: track)
                guard seenIDs.insert(track.id).inserted, seenSigs.insert(sig).inserted else { continue }
                result.append(track)
                if result.count >= limit { return result }
            }
        }
        return result
    }

    nonisolated static func normalizedSignature(for track: Track) -> String {
        let name = track.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let artist = track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(name)|\(artist)"
    }

    /// Returns the platforms currently configured to participate in Aggregate Roaming.
    var selectedProviders: [MusicProvider] {
        let available = AggregateMode.shared.browsingProviders
        let configured = SettingsManager.shared.aggregateRoamingProviders
        guard !configured.isEmpty else { return available }
        let wanted = Set(configured)
        let filtered = available.filter { wanted.contains($0.rawValue) }
        return filtered.isEmpty ? available : filtered
    }

    func isProviderSelected(_ provider: MusicProvider) -> Bool {
        let configured = SettingsManager.shared.aggregateRoamingProviders
        if configured.isEmpty { return true }
        return configured.contains(provider.rawValue)
    }

    func setProvider(_ provider: MusicProvider, selected: Bool) {
        let available = AggregateMode.shared.browsingProviders.map(\.rawValue)
        var current = SettingsManager.shared.aggregateRoamingProviders
        if current.isEmpty { current = available }
        if selected {
            if !current.contains(provider.rawValue) { current.append(provider.rawValue) }
        } else {
            current.removeAll { $0 == provider.rawValue }
        }
        // Never allow an empty selection; keep at least one platform.
        if current.isEmpty { current = [provider.rawValue] }
        SettingsManager.shared.aggregateRoamingProviders = current
    }

    func roamingMode(for provider: MusicProvider) -> PlatformRoamingMode {
        let raw = SettingsManager.shared.aggregateRoamingModes[provider.rawValue]
        return raw.flatMap(PlatformRoamingMode.init(rawValue:)) ?? .auto
    }

    func setRoamingMode(_ mode: PlatformRoamingMode, for provider: MusicProvider) {
        var map = SettingsManager.shared.aggregateRoamingModes
        map[provider.rawValue] = mode.rawValue
        SettingsManager.shared.aggregateRoamingModes = map
    }

    /// The banner subtitle: the pools feeding the session, by name — the ones
    /// that contributed once a batch has landed, the configured ones before.
    var activeSourcesSummary: String {
        if !activeSourceLabels.isEmpty { return activeSourceLabels.joined(separator: " + ") }
        let labels = selectedProviders.flatMap { Self.predictedLabels(for: $0, mode: roamingMode(for: $0)) }
        if labels.isEmpty { return "请先登录任意音乐平台" }
        return labels.joined(separator: " + ")
    }

    /// What a platform's continuous mix is called there.
    nonisolated static func mixName(for provider: MusicProvider) -> String {
        switch provider.homeContinuousMix {
        case .guessYouLike: return "猜你喜欢"
        case .scenes: return "漫游推荐"
        case .personalFM: return "私人漫游"
        case nil: return "私人FM"
        }
    }

    nonisolated private static func label(_ provider: MusicProvider, _ pool: String) -> String {
        "\(provider.shortName)·\(pool)"
    }

    /// Pools a configured platform is expected to contribute, before fetching.
    nonisolated static func predictedLabels(for provider: MusicProvider, mode: PlatformRoamingMode) -> [String] {
        switch mode {
        case .personalFM:
            return [label(provider, mixName(for: provider))]
        case .daily:
            return [label(provider, provider.homeDailyTitle)]
        case .discovery:
            return [label(provider, "猜你喜欢")]
        case .auto:
            var labels: [String] = []
            if provider.homeContinuousMix != nil || provider.supports(.personalFM) {
                labels.append(label(provider, mixName(for: provider)))
            }
            if provider.supports(.dailySongs) {
                labels.append(label(provider, provider.homeDailyTitle))
            }
            if labels.isEmpty { labels.append(label(provider, "猜你喜欢")) }
            return labels
        }
    }

    /// Starts a fresh Cross-Platform Aggregate Roaming session and plays immediately.
    func startRoaming(in player: PlayerService? = nil) async {
        await beginSession(in: player ?? PlayerService.shared, avoidingPlayed: false)
    }

    /// 「换一批」: a new batch replaces the queue and plays from its head,
    /// avoiding everything the session already played. When the pools have
    /// nothing unplayed left, the memory resets and a fresh batch plays.
    func refreshBatch(in player: PlayerService? = nil) async {
        await beginSession(in: player ?? PlayerService.shared, avoidingPlayed: isActiveSession)
    }

    private func beginSession(in player: PlayerService, avoidingPlayed: Bool) async {
        guard !isLoading else { return }
        let providers = selectedProviders
        guard !providers.isEmpty else {
            lastError = "请先登录至少一个音乐平台后再开启聚合漫游"
            ToastCenter.shared.show("请先登录至少一个音乐平台")
            return
        }

        isLoading = true
        lastError = nil
        defer { isLoading = false }

        var batch = await fetchBatch(from: providers, excludingIDs: [],
                                     excludingSignatures: avoidingPlayed ? seenTrackSignatures : [])
        if batch.tracks.isEmpty, avoidingPlayed {
            // Everything on offer was already played: forget and start over.
            seenTrackSignatures = []
            batch = await fetchBatch(from: providers, excludingIDs: [], excludingSignatures: [])
        }
        guard !batch.tracks.isEmpty else {
            lastError = "暂时没有拉取到漫游推荐歌曲，请稍后重试"
            ToastCenter.shared.show("暂时没有获取到聚合漫游歌曲，请稍后重试")
            return
        }

        if !avoidingPlayed { seenTrackSignatures = [] }
        seenTrackSignatures.formUnion(batch.tracks.map(Self.normalizedSignature(for:)))
        trimSeenSignatures(queue: batch.tracks)
        activeProviders = providers
        activeSourceLabels = batch.labels
        totalTracksQueued = batch.tracks.count
        isActiveSession = true
        player.play(tracks: batch.tracks, source: .daily)
        RunLog.info(.playback, "启动跨平台聚合漫游：\(batch.labels.joined(separator: " + "))，载入 \(batch.tracks.count) 首")
    }

    /// Appends another batch of deduplicated cross-platform roaming songs into the active queue.
    func appendMore(to player: PlayerService? = nil, silent: Bool = false) async {
        let player = player ?? PlayerService.shared
        guard !isLoading else { return }
        let providers = selectedProviders
        guard !providers.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }

        let existingIDs = Set(player.activeQueue.map(\.id))
        let batch = await fetchBatch(from: providers, excludingIDs: existingIDs,
                                     excludingSignatures: seenTrackSignatures)
        guard !batch.tracks.isEmpty else {
            if !silent { ToastCenter.shared.show("已加载全部可用漫游曲目") }
            return
        }
        seenTrackSignatures.formUnion(batch.tracks.map(Self.normalizedSignature(for:)))
        trimSeenSignatures(queue: player.activeQueue + batch.tracks)
        if !batch.labels.isEmpty { activeSourceLabels = batch.labels }
        player.appendToQueue(batch.tracks)
        totalTracksQueued += batch.tracks.count
        if !silent { ToastCenter.shared.show("已为聚合漫游续播 \(batch.tracks.count) 首新歌") }
    }

    private func trimSeenSignatures(queue: [Track]) {
        guard seenTrackSignatures.count > Self.seenCap else { return }
        seenTrackSignatures = Set(queue.map(Self.normalizedSignature(for:)))
    }

    private struct Batch {
        var tracks: [Track] = []
        var labels: [String] = []
    }

    /// Every platform is asked at once; buckets keep platform order so the
    /// interleave takes turns evenly regardless of who answered first.
    private func fetchBatch(
        from providers: [MusicProvider],
        excludingIDs: Set<Int>,
        excludingSignatures: Set<String>
    ) async -> Batch {
        let fetched: [(index: Int, tracks: [Track], labels: [String])] = await withTaskGroup(
            of: (Int, [Track], [String]).self
        ) { group in
            for (index, provider) in providers.enumerated() {
                let mode = roamingMode(for: provider)
                group.addTask { @MainActor in
                    let result = await self.fetchTracks(for: provider, mode: mode)
                    return (index, result.tracks, result.labels)
                }
            }
            var results: [(Int, [Track], [String])] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map { (index: $0.0, tracks: $0.1, labels: $0.2) }
        }
        var labels: [String] = []
        for entry in fetched where !entry.tracks.isEmpty {
            for label in entry.labels where !labels.contains(label) { labels.append(label) }
        }
        let tracks = Self.interleaveAndDeduplicate(
            buckets: fetched.map { $0.tracks.shuffled() },
            excludingIDs: excludingIDs,
            excludingSignatures: excludingSignatures,
            limit: 60
        )
        return Batch(tracks: tracks, labels: labels)
    }

    /// One platform's pools for the mode, with the names of the pools that
    /// actually gave songs. Smart mode merges every pool the platform has:
    /// personal FM / 心动， daily songs, discovery shelves, 专属好歌 and a
    /// radar playlist, so the batch is not one feed wearing a new name.
    private func fetchTracks(for provider: MusicProvider, mode: PlatformRoamingMode)
        async -> (tracks: [Track], labels: [String]) {
        // First pull any already-warm home snapshot songs for instant zero-latency inclusion.
        let home = AggregateHomeModel.shared.home(of: provider)
        // Warm home values, read up front so the pool builders below only
        // touch value types across their suspension points.
        let cachedDaily = home?.daily ?? []
        let cachedDailyTitle = home?.dailyTitle ?? provider.homeDailyTitle
        var cachedDiscovery: [(slot: HomeDiscoverySlot, tracks: [Track])] = []
        if let home {
            for slot in home.songSlots {
                if case .songs(let tracks) = home.discovery.contents[slot], !tracks.isEmpty {
                    cachedDiscovery.append((slot, tracks))
                }
            }
        }
        let cachedSuggested = home?.suggestions.songTracks ?? []
        let cachedLiked = home?.suggestions.likedTracks ?? []
        let cachedRadar = home?.radars.first
        var pools: [(label: String, tracks: [Track])] = []

        await MusicProviderContext.scope(provider) {
            func add(_ pool: String, _ tracks: [Track]) {
                let fresh = tracks.filteringEnglishSongs()
                if !fresh.isEmpty { pools.append((Self.label(provider, pool), fresh)) }
            }
            func addFM() async {
                guard provider.supports(.personalFM), let fm = try? await MusicLibrary.personalFM() else { return }
                add(Self.mixName(for: provider), fm)
            }
            func addDaily(limit: Int) async {
                if !cachedDaily.isEmpty {
                    add(cachedDailyTitle, Array(cachedDaily.prefix(limit)))
                } else if provider.supports(.dailySongs),
                          let daily = try? await MusicLibrary.dailyRecommendSongs() {
                    add(provider.homeDailyTitle, Array(daily.prefix(limit)))
                }
            }
            func addDiscovery(limit: Int) async {
                var named = false
                for entry in cachedDiscovery {
                    add(provider.homeTitle(for: entry.slot), Array(entry.tracks.prefix(limit)))
                    named = true
                }
                if !named, let feed = try? await MusicLibrary.homeDiscovery(refresh: false) {
                    for (slot, value) in feed {
                        if case .songs(let tracks) = value, !tracks.isEmpty {
                            add(provider.homeTitle(for: slot), Array(tracks.prefix(limit)))
                        }
                    }
                }
            }
            func addSuggestions() {
                add("专属好歌", Array(cachedSuggested.prefix(15)))
                add("相似好歌", Array(cachedLiked.prefix(10)))
            }
            func addRadar() async {
                guard let radar = cachedRadar,
                      let detail = try? await MusicLibrary.playlistDetail(id: radar.id) else { return }
                add(radar.title, Array(detail.playlist.tracks.prefix(12)))
            }

            switch mode {
            case .personalFM:
                await addFM()
                if pools.isEmpty { await addDaily(limit: 15) }
            case .daily:
                await addDaily(limit: 60)
            case .discovery:
                await addDiscovery(limit: 20)
                addSuggestions()
            case .auto:
                await addFM()
                await addDaily(limit: 15)
                await addDiscovery(limit: 15)
                addSuggestions()
                await addRadar()
                if pools.isEmpty, let top = try? await MusicLibrary.homeTopSongs(areaID: 0) {
                    add("热门精选", Array(top.prefix(18)))
                }
            }
        }

        // Fall back to cached daily/discovery if network partially missed.
        if pools.isEmpty {
            if !cachedDaily.isEmpty {
                pools.append((Self.label(provider, cachedDailyTitle), Array(cachedDaily.prefix(15))))
            }
            for entry in cachedDiscovery {
                pools.append((Self.label(provider, provider.homeTitle(for: entry.slot)),
                              Array(entry.tracks.prefix(15))))
            }
        }

        // Merge the pools round-robin so no single feed fills the bucket,
        // dropping repeats inside the platform before the cross-platform pass.
        var seen = Set<String>()
        var merged: [Track] = []
        let maxCount = pools.map(\.tracks.count).max() ?? 0
        for row in 0..<maxCount {
            for pool in pools where row < pool.tracks.count {
                let track = pool.tracks[row]
                if seen.insert(Self.normalizedSignature(for: track)).inserted { merged.append(track) }
            }
        }
        // Daily/FM batches arrive filtered already; discovery and chart
        // songs collected here do not, so filter the whole bucket.
        return (merged.filteringEnglishSongs(), pools.map(\.label))
    }
}
