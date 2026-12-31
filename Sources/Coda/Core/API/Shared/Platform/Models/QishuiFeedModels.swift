import Foundation

struct QishuiListeningScene: Identifiable, Codable, Hashable {
    let title: String
    let mode: String
    let sceneID: Int?

    var id: String { mode }

    static let defaultRecommendation = Self(title: String(localized: "默认推荐"), mode: "default", sceneID: nil)

    static let preferences = [
        defaultRecommendation,
        Self(title: String(localized: "熟悉模式"), mode: "familiar", sceneID: nil),
        Self(title: String(localized: "新鲜模式"), mode: "fresh", sceneID: nil)
    ]

    /// Only the modes kept on the home page, in order: 默认推荐、失恋必听、
    /// 熟悉模式、深夜 emo、沉浸 0.8X、抖音漫游. Server queue types arrive
    /// as "scene_mode_<name>"; the immersion mode's queue type is not known
    /// ahead of time, so it is matched by its title, and only the 0.8 speed.
    static func kept(_ scenes: [QishuiListeningScene]) -> [QishuiListeningScene] {
        let order = ["default", "breakup", "familiar", "emo"]
        // The built-in 默认推荐 / 熟悉模式 fill in when the server list
        // omits them; a server entry of the same rank wins.
        let all = scenes + preferences
        let hasImmersion08 = all.contains { $0.title.contains("沉浸") && $0.title.contains("0.8") }
        func rank(of scene: QishuiListeningScene) -> Int? {
            let key = scene.mode.hasPrefix("scene_mode_")
                ? String(scene.mode.dropFirst("scene_mode_".count)) : scene.mode
            if let index = order.firstIndex(of: key) { return index }
            if scene.title.contains("沉浸") {
                // Several immersion speeds arrive; only the 0.8 one is
                // kept, unless none is labelled with its speed.
                return (!hasImmersion08 || scene.title.contains("0.8")) ? 4 : nil
            }
            if key == "douyin_roam" || scene.title.contains("抖音漫游") { return 5 }
            // Title fallbacks, in case a queue type is renamed server-side.
            if scene.title.contains("失恋") { return 1 }
            if scene.title.contains("熟悉") { return 2 }
            if scene.title.contains("深夜") || scene.title.lowercased().contains("emo") { return 3 }
            if scene.title.contains("默认") { return 0 }
            return nil
        }
        var seen = Set<Int>()
        return all
            .compactMap { scene in rank(of: scene).map { (rank: $0, scene: scene) } }
            .sorted { $0.rank < $1.rank }
            .filter { seen.insert($0.rank).inserted }
            .map { $0.scene }
    }
}

/// The last known modes, shown at once while fresh ones load.
enum QishuiSceneCache {
    private static func key(_ userID: String) -> String { "qishui.scenes.v1.\(userID)" }

    static func load(userID: String, defaults: UserDefaults = .standard) -> [QishuiListeningScene] {
        guard let data = defaults.data(forKey: key(userID)) else { return [] }
        return (try? JSONDecoder().decode([QishuiListeningScene].self, from: data)) ?? []
    }

    static func save(_ scenes: [QishuiListeningScene], userID: String, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(scenes) else { return }
        defaults.set(data, forKey: key(userID))
    }
}

struct QishuiFeedState: Codable, Hashable {
    enum Kind: Codable, Hashable {
        case scene(QishuiListeningScene)
        case radio(id: String, QishuiRadioReference)
    }

    let kind: Kind
    let startedAt: Int64
    var requestCount = 0
    var cursor = ""
    var hasMore = true
}

struct QishuiFeedPage {
    let songs: [ProviderSong]
    let state: QishuiFeedState
}

struct QishuiPlayedMedia {
    let id: String
    let duration: Int
    let milliseconds: Int

    init?(track: Track?, position: TimeInterval) {
        guard let track, let song = track.platformSong, song.source == .qishui else { return nil }
        let id = song.qishui?.trackID ?? song.platformHandle
        guard !id.isEmpty, track.duration.isFinite, position.isFinite, position > 0 else { return nil }
        self.id = id
        duration = Int(max(0, track.duration))
        milliseconds = Int(min(position, max(0, track.duration)) * 1000)
    }

    var json: JSONValue {
        ["media_id": .string(id), "type": "track",
         "duration": .number(Double(duration)), "played_mills": .number(Double(milliseconds))]
    }
}

/// Listening scenes and continuous scene/radio feeds (Qishui's home modes).
@MainActor
protocol PlatformQishuiFeed: MusicPlatform {
    func listeningScenes() async throws -> [QishuiListeningScene]
    func continueQishuiFeed(_ state: QishuiFeedState, excluding ids: Set<String>,
                            played: [QishuiPlayedMedia]) async throws -> QishuiFeedPage
}

@MainActor
final class QishuiQueueContinuation {
    private var task: Task<Void, Never>?
    private var history: [QishuiPlayedMedia] = []
    /// The kept listening modes, fetched once and reused to widen the
    /// default recommendation pool (see `load`).
    private var cachedScenes: [QishuiListeningScene] = []

    func cancel() {
        task?.cancel()
        task = nil
    }

    func reset() {
        cancel()
        history.removeAll()
    }

    func record(_ track: Track?, position: TimeInterval) {
        guard let media = QishuiPlayedMedia(track: track, position: position) else { return }
        history.removeAll { $0.id == media.id }
        history.insert(media, at: 0)
        if history.count > 20 { history.removeLast() }
    }

    func load(_ state: QishuiFeedState, excluding tracks: [Track], played: [QishuiPlayedMedia]? = nil,
              completion: @escaping (Result<(tracks: [Track], state: QishuiFeedState), Error>) -> Void) {
        guard let feed = MusicProvider.qishui.platform as? any PlatformQishuiFeed else {
            completion(.failure(MusicProviderError.unsupported))
            return
        }
        guard task == nil else { return }
        let ids = Set(tracks.compactMap { track -> String? in
            guard let song = track.platformSong, song.source == .qishui else { return nil }
            return song.qishui?.trackID ?? song.platformHandle
        })
        let played = played ?? history
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do {
                // One page is often only a handful of songs, and filtering
                // likely-English songs shrinks it further, so keep paging
                // (following the feed cursor) until the batch is usable.
                // A named mode （失恋必听 / 深夜 emo / …) stays pure and just
                // pages deeper; the default recommendation （汽水推荐） also
                // merges one page from every other kept mode, deduped and
                // interleaved, so its pool is as varied as the official
                // app's feed instead of a single narrow stream.
                let isDefaultScene: Bool = {
                    guard case .scene(let scene) = state.kind else { return false }
                    return scene.mode == "default" || scene.title.contains("默认")
                }()
                func isDouyinScene(_ scene: QishuiListeningScene) -> Bool {
                    scene.mode.contains("douyin_roam") || scene.title.contains("抖音漫游")
                }
                let isDouyinFeed: Bool = {
                    guard case .scene(let scene) = state.kind else { return false }
                    return isDouyinScene(scene)
                }()
                var state = state
                var excluding = ids
                var seen = Set<Int>()
                var collected: [Track] = []
                // 抖音漫游 on its own also pages deeper: its pool felt
                // scarce at the named-mode depth.
                let primaryTarget = isDefaultScene ? 20 : (isDouyinFeed ? 60 : 40)
                for _ in 0..<(isDefaultScene ? 4 : (isDouyinFeed ? 12 : 8)) {
                    let page = try await MusicProviderContext.scope(.qishui) {
                        try await feed.continueQishuiFeed(state, excluding: excluding, played: played)
                    }
                    try Task.checkCancellation()
                    state = page.state
                    for song in page.songs {
                        let id = song.qishui?.trackID ?? song.platformHandle
                        if !id.isEmpty { excluding.insert(id) }
                    }
                    let tracks = try PlatformCatalogStore.shared.tracks(page.songs)
                        .filteringEnglishSongs()
                        .filter { seen.insert($0.id).inserted }
                    collected.append(contentsOf: tracks)
                    if collected.count >= primaryTarget || !state.hasMore || page.songs.isEmpty { break }
                }
                if isDefaultScene {
                    if cachedScenes.isEmpty {
                        let loaded = (try? await MusicProviderContext.scope(.qishui) {
                            try await feed.listeningScenes()
                        }) ?? []
                        cachedScenes = QishuiListeningScene.kept(loaded)
                    }
                    var douyinTracks: [Track] = []
                    var merged: [[Track]] = []
                    var total = collected.count
                    // 抖音漫游 is fetched FIRST and paged deeper. It used
                    // to sit last in kept order behind a total>=60 break,
                    // so the earlier modes filled the batch and Douyin
                    // songs often never made it in at all.
                    let extraScenes = cachedScenes.filter {
                        $0.mode != "default" && !$0.title.contains("默认")
                    }
                    let orderedScenes = extraScenes.filter(isDouyinScene)
                        + extraScenes.filter { !isDouyinScene($0) }
                    for scene in orderedScenes {
                        let douyin = isDouyinScene(scene)
                        if !douyin && total >= 70 { break }
                        var sceneState = QishuiFeedState(
                            kind: .scene(scene),
                            startedAt: Int64(Date().timeIntervalSince1970))
                        var sceneTracks: [Track] = []
                        for _ in 0..<(douyin ? 4 : 1) {
                            let requestState = sceneState
                            // A mode that fails to load must not sink the batch.
                            guard let page = try? await MusicProviderContext.scope(.qishui, { () async throws -> QishuiFeedPage in
                                try await feed.continueQishuiFeed(requestState, excluding: excluding, played: played)
                            }) else { break }
                            try Task.checkCancellation()
                            sceneState = page.state
                            for song in page.songs {
                                let id = song.qishui?.trackID ?? song.platformHandle
                                if !id.isEmpty { excluding.insert(id) }
                            }
                            let tracks = (try? PlatformCatalogStore.shared.tracks(page.songs))?
                                .filteringEnglishSongs()
                                .filter { seen.insert($0.id).inserted } ?? []
                            sceneTracks.append(contentsOf: tracks)
                            if page.songs.isEmpty || !sceneState.hasMore { break }
                            if douyin && sceneTracks.count >= 20 { break }
                        }
                        if !sceneTracks.isEmpty {
                            if douyin { douyinTracks = sceneTracks } else { merged.append(sceneTracks) }
                            total += sceneTracks.count
                        }
                    }
                    if !douyinTracks.isEmpty || !merged.isEmpty {
                        // Two from the default stream, one Douyin song,
                        // then one from the next other mode in rotation,
                        // so Douyin songs are a steady share of the queue
                        // instead of a rarity.
                        var primary = collected[...]
                        var douyin = douyinTracks[...]
                        var queues = merged.map { $0[...] }
                        var mixed: [Track] = []
                        var rotation = 0
                        while !primary.isEmpty || !douyin.isEmpty
                                || queues.contains(where: { !$0.isEmpty }) {
                            mixed.append(contentsOf: primary.prefix(2))
                            primary = primary.dropFirst(2)
                            if let next = douyin.first {
                                mixed.append(next)
                                douyin = douyin.dropFirst()
                            }
                            for _ in queues.indices {
                                let index = rotation % queues.count
                                rotation += 1
                                if let next = queues[index].first {
                                    mixed.append(next)
                                    queues[index] = queues[index].dropFirst()
                                    break
                                }
                            }
                        }
                        collected = mixed
                    }
                }
                completion(.success((collected, state)))
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error))
            }
        }
    }
}
