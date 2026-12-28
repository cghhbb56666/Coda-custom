import SwiftUI

/// 「全平台收藏」: every signed-in platform's liked and self-made playlists
/// merged into one card in the music library, played interleaved across
/// platforms (the card the user liked in another Coda fork). With
/// 「同步跟随」 on, new liked/self-made playlists join by themselves and
/// unchecking one only excludes that list; with it off, the checked set is
/// frozen as chosen. Track lists are fetched only when the card is played
/// or opened — showing the library never pulls hundreds of songs.
@MainActor
final class AllPlatformFavoritesStore: ObservableObject {
    static let shared = AllPlatformFavoritesStore()

    @Published private(set) var followSync: Bool
    @Published private(set) var dedupe: Bool
    @Published private(set) var shuffleOnPlay: Bool
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var isLoading = false
    @Published private(set) var failures: [String] = []

    private var excluded: Set<String>
    private var extra: Set<String>
    private var manual: Set<String>
    private var contents: [String: PlaylistContent] = [:]
    private var loadedKey: String?

    private enum Key {
        static let follow = "allPlatformFavorites.followSync"
        static let dedupe = "allPlatformFavorites.dedupe"
        static let shuffle = "allPlatformFavorites.shuffleOnPlay"
        static let excluded = "allPlatformFavorites.excluded"
        static let extra = "allPlatformFavorites.extra"
        static let manual = "allPlatformFavorites.manual"
    }

    private init() {
        let defaults = UserDefaults.standard
        followSync = defaults.object(forKey: Key.follow) as? Bool ?? true
        dedupe = defaults.object(forKey: Key.dedupe) as? Bool ?? true
        shuffleOnPlay = defaults.bool(forKey: Key.shuffle)
        excluded = Set(defaults.stringArray(forKey: Key.excluded) ?? [])
        extra = Set(defaults.stringArray(forKey: Key.extra) ?? [])
        manual = Set(defaults.stringArray(forKey: Key.manual) ?? [])
    }

    // MARK: - Which playlists are in

    /// Every playlist of every signed-in platform, liked first per platform.
    func allEntries() -> [LibraryPlaylistEntry] {
        let mode = AggregateMode.shared
        return mode.providers.flatMap { provider in
            mode.orderedPlaylists(of: provider, likedID: likedID(of: provider))
                .map { LibraryPlaylistEntry(playlist: $0, provider: provider) }
        }
    }

    func includedEntries() -> [LibraryPlaylistEntry] {
        allEntries().filter { isIncluded($0) }
    }

    func isIncluded(_ entry: LibraryPlaylistEntry) -> Bool {
        if !followSync { return manual.contains(entry.id) }
        if extra.contains(entry.id) { return true }
        return isOwn(entry) && !excluded.contains(entry.id)
    }

    /// Liked lists and lists the user made follow along; saved lists only
    /// join when checked by hand.
    private func isOwn(_ entry: LibraryPlaylistEntry) -> Bool {
        entry.playlist.isLikedSongsList
            || entry.playlist.id == likedID(of: entry.provider)
            || AggregateMode.shared.isCreated(entry.playlist, on: entry.provider)
    }

    private func likedID(of provider: MusicProvider) -> Int? {
        let account = AccountStore.shared
        return provider == account.provider ? account.likedSongsPlaylist?.id : nil
    }

    func setIncluded(_ entry: LibraryPlaylistEntry, included: Bool) {
        if followSync {
            if isOwn(entry) {
                if included { excluded.remove(entry.id) } else { excluded.insert(entry.id) }
                save(excluded, Key.excluded)
            } else {
                if included { extra.insert(entry.id) } else { extra.remove(entry.id) }
                save(extra, Key.extra)
            }
        } else {
            if included { manual.insert(entry.id) } else { manual.remove(entry.id) }
            save(manual, Key.manual)
        }
        loadedKey = nil
        objectWillChange.send()
    }

    /// Turning follow off freezes the set as it stands; turning it back on
    /// resumes following liked/self-made lists (with the exclusions kept).
    func setFollowSync(_ on: Bool) {
        guard on != followSync else { return }
        if !on {
            manual = Set(includedEntries().map(\.id))
            save(manual, Key.manual)
        }
        followSync = on
        UserDefaults.standard.set(on, forKey: Key.follow)
        loadedKey = nil
    }

    func setDedupe(_ on: Bool) {
        dedupe = on
        UserDefaults.standard.set(on, forKey: Key.dedupe)
        loadedKey = nil
    }

    func setShuffleOnPlay(_ on: Bool) {
        shuffleOnPlay = on
        UserDefaults.standard.set(on, forKey: Key.shuffle)
    }

    private func save(_ set: Set<String>, _ key: String) {
        UserDefaults.standard.set(set.sorted(), forKey: key)
    }

    // MARK: - Loading and playing

    private var selectionKey: String {
        includedEntries().map(\.id).joined(separator: ",") + "|dedupe=\(dedupe)"
    }

    /// Fetches the included playlists side by side and interleaves them by
    /// platform. Cached until the selection changes; `force` re-reads.
    @discardableResult
    func load(force: Bool = false) async -> [Track] {
        let entries = includedEntries()
        let key = selectionKey
        if !force, loadedKey == key, !tracks.isEmpty { return tracks }
        guard !entries.isEmpty else {
            tracks = []
            failures = []
            loadedKey = key
            return []
        }
        if isLoading {
            // Another caller (card vs detail page) is already fetching the
            // same lists; wait for it instead of starting a second pass.
            for _ in 0..<300 where isLoading {
                try? await Task.sleep(for: .milliseconds(200))
            }
            if loadedKey == key, !tracks.isEmpty { return tracks }
            guard !isLoading else { return tracks }
        }
        isLoading = true
        defer { isLoading = false }

        let sources = entries.map { entry in (entry: entry, content: content(for: entry)) }
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                group.addTask { @MainActor in
                    await source.content.load(summary: source.entry.playlist, background: !force)
                }
            }
        }

        var buckets: [[Track]] = []
        var providersInOrder: [MusicProvider] = []
        for source in sources {
            if let index = providersInOrder.firstIndex(of: source.entry.provider) {
                buckets[index].append(contentsOf: source.content.orderedTracks)
            } else {
                providersInOrder.append(source.entry.provider)
                buckets.append(source.content.orderedTracks)
            }
        }
        failures = sources.compactMap { source in
            source.content.errorMessage.map { "\(source.entry.provider.name)：\($0)" }
        }
        tracks = Self.interleave(buckets: buckets, dedupe: dedupe)
        loadedKey = tracks.isEmpty ? nil : key
        return tracks
    }

    private func content(for entry: LibraryPlaylistEntry) -> PlaylistContent {
        if let existing = contents[entry.id] { return existing }
        let content = PlaylistContent(playlistID: entry.playlist.id)
        contents[entry.id] = content
        return content
    }

    /// Round-robin across platforms so no platform's list plays out first.
    /// The same song on several platforms keeps its first (highest-ranked
    /// platform) copy when deduping; identical track IDs never repeat,
    /// because the queue addresses songs by ID.
    nonisolated static func interleave(buckets: [[Track]], dedupe: Bool) -> [Track] {
        var seenIDs = Set<Int>()
        var seenSignatures = Set<String>()
        var result: [Track] = []
        for row in 0..<(buckets.map(\.count).max() ?? 0) {
            for bucket in buckets where row < bucket.count {
                let track = bucket[row]
                guard seenIDs.insert(track.id).inserted else { continue }
                if dedupe {
                    let signature = AggregateRoamingService.normalizedSignature(for: track)
                    guard seenSignatures.insert(signature).inserted else { continue }
                }
                result.append(track)
            }
        }
        return result
    }

    func play(shuffled: Bool? = nil) async {
        let loaded = await load()
        guard !loaded.isEmpty else {
            ToastCenter.shared.show(String(localized: "全平台收藏暂时没有拉到歌曲，请稍后重试"))
            return
        }
        let queue = (shuffled ?? shuffleOnPlay) ? loaded.shuffled() : loaded
        PlayerService.shared.play(tracks: queue, source: .none)
        let platforms = Set(includedEntries().map(\.provider)).count
        ToastCenter.shared.show(String(localized: "全平台收藏 \(queue.count) 首 · \(platforms) 个平台穿插播放"))
    }
}

/// The card at the top of the music library, matching the fork's layout:
/// cover collage with a heart, title with a 同步跟随 badge, counts, platform
/// marks, a red play button and a settings button.
struct AllPlatformFavoritesCard: View {
    @ObservedObject private var store = AllPlatformFavoritesStore.shared
    @ObservedObject private var mode = AggregateMode.shared
    @Environment(\.openDestination) private var openDestination
    @Environment(\.colorScheme) private var colorScheme
    @State private var showSettings = false

    var body: some View {
        let included = store.includedEntries()
        let providers = mode.providers.filter { provider in included.contains { $0.provider == provider } }
        let total = included.reduce(0) { $0 + $1.playlist.trackCount }
        HStack(spacing: Theme.Spacing.control) {
            Button { openDestination(.allPlatformFavorites) } label: {
                HStack(spacing: Theme.Spacing.control) {
                    collage(included)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: Theme.Spacing.small) {
                            Text("全平台收藏")
                                .font(Theme.Typography.cardTitle)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(store.followSync ? "同步跟随" : "手动选择")
                                .font(Theme.Typography.badge)
                                .foregroundStyle(Theme.accentDeep)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Theme.accent.opacity(0.14), in: Capsule())
                        }
                        Text("\(providers.count) 个平台 · \(included.count) 张歌单 · \(total) 首")
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .monospacedDigit()
                        HStack(spacing: Theme.Spacing.small) {
                            PlatformMarkRow(providers: providers, size: 14)
                            Text("各平台穿插播放")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                Task { await store.play() }
            } label: {
                Group {
                    if store.isLoading {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .offset(x: 1)
                    }
                }
                .frame(width: 44, height: 44)
                .background(Theme.accentGradient, in: Circle())
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(store.isLoading || included.isEmpty)
            .accessibilityLabel("播放全平台收藏")

            Button { showSettings = true } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.07), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("全平台收藏设置")
        }
        .padding(Theme.Spacing.control)
        .background(Theme.LikedMusic.surface(colorScheme),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .sheet(isPresented: $showSettings) { AllPlatformFavoritesSettings() }
    }

    private func collage(_ included: [LibraryPlaylistEntry]) -> some View {
        let covers = Array(included.prefix(4))
        return ZStack(alignment: .bottomTrailing) {
            Group {
                if covers.count >= 4 {
                    VStack(spacing: 2) {
                        HStack(spacing: 2) { cover(covers[0]); cover(covers[1]) }
                        HStack(spacing: 2) { cover(covers[2]); cover(covers[3]) }
                    }
                } else if let first = covers.first {
                    CachedAsyncImage(url: first.playlist.coverURL?.resizedImageURL(192))
                        .frame(width: 62, height: 62)
                        .clipped()
                } else {
                    ZStack {
                        Theme.accent.opacity(0.16)
                        Image(systemName: "heart.fill").foregroundStyle(Theme.accent)
                    }
                    .frame(width: 62, height: 62)
                }
            }
            .frame(width: 62, height: 62)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))

            Image(systemName: "heart.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Theme.accent, in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.9), lineWidth: 1.5))
                .offset(x: 4, y: 4)
        }
        .accessibilityHidden(true)
    }

    private func cover(_ entry: LibraryPlaylistEntry) -> some View {
        CachedAsyncImage(url: entry.playlist.coverURL?.resizedImageURL(128))
            .frame(width: 30, height: 30)
            .clipped()
    }
}

/// Which playlists join 全平台收藏, and how it plays.
struct AllPlatformFavoritesSettings: View {
    @ObservedObject private var store = AllPlatformFavoritesStore.shared
    @ObservedObject private var mode = AggregateMode.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("同步跟随", isOn: Binding(
                        get: { store.followSync },
                        set: { store.setFollowSync($0) }))
                    Toggle("同歌去重", isOn: Binding(
                        get: { store.dedupe },
                        set: { store.setDedupe($0) }))
                    Toggle("播放时打乱", isOn: Binding(
                        get: { store.shuffleOnPlay },
                        set: { store.setShuffleOnPlay($0) }))
                } footer: {
                    Text(store.followSync
                         ? "各平台「我喜欢」和自建歌单自动加入，收藏的歌单勾选后加入；取消勾选的歌单不再跟随。"
                         : "只播放下面勾选的歌单，新歌单不会自动加入。")
                }
                ForEach(mode.providers) { provider in
                    let entries = store.allEntries().filter { $0.provider == provider }
                    if !entries.isEmpty {
                        Section(provider.name) {
                            ForEach(entries) { entry in
                                Toggle(isOn: Binding(
                                    get: { store.isIncluded(entry) },
                                    set: { store.setIncluded(entry, included: $0) })) {
                                    HStack(spacing: Theme.Spacing.control) {
                                        CachedAsyncImage(url: entry.playlist.coverURL?.resizedImageURL(96))
                                            .frame(width: 36, height: 36)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small,
                                                                          style: .continuous))
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(entry.playlist.name).lineLimit(1)
                                            Text("\(entry.playlist.trackCount) 首")
                                                .font(Theme.Typography.caption)
                                                .foregroundStyle(.secondary)
                                                .monospacedDigit()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("全平台收藏")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }
}

/// The merged list itself: interleaved across platforms, searchable.
struct AllPlatformFavoritesView: View {
    @ObservedObject private var store = AllPlatformFavoritesStore.shared
    @ObservedObject private var mode = AggregateMode.shared
    @State private var filter = ""
    @State private var showSettings = false
    private var trackLayout = MusicLibraryTrackLayout()

    var body: some View {
        let included = store.includedEntries()
        let providers = mode.providers.filter { provider in included.contains { $0.provider == provider } }
        let queue = store.tracks
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayed = query.isEmpty ? queue : queue.filter {
            $0.name.localizedStandardContains(query)
                || $0.artistNames.localizedStandardContains(query)
                || $0.album.name.localizedStandardContains(query)
        }
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                header(providers: providers, playlistCount: included.count, queue: queue)
                if store.isLoading && queue.isEmpty {
                    MusicLibraryLoadingView()
                } else if included.isEmpty {
                    EmptyStateView(icon: "heart", title: "还没有选歌单",
                                   subtitle: "点右上角设置，勾选要合并的歌单")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else if queue.isEmpty {
                    EmptyStateView(icon: "heart", title: "暂时没有拉到歌曲",
                                   subtitle: "下拉重试，或检查各平台登录状态")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else if displayed.isEmpty {
                    EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲")
                        .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    MusicTrackPanel(tracks: displayed, source: .none, playbackQueue: queue)
                }
                if !store.failures.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        ForEach(store.failures, id: \.self) { failure in
                            Text(failure).lineLimit(2)
                        }
                    }
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.component)
        }
        .background(trackLayout.background)
        .environment(\.trackVersions, Self.platforms(queue))
        .navigationTitle("全平台收藏")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showSettings = true } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("全平台收藏设置")
            }
        }
        .sheet(isPresented: $showSettings) { AllPlatformFavoritesSettings() }
        .task(id: included.map(\.id).joined(separator: ",") + "|dedupe=\(store.dedupe)") {
            await store.load()
        }
        .refreshable { await store.load(force: true) }
    }

    private func header(providers: [MusicProvider], playlistCount: Int, queue: [Track]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            HStack(spacing: Theme.Spacing.small) {
                PlatformMarkRow(providers: providers, size: 16)
                Text("\(providers.count) 个平台 · \(playlistCount) 张歌单 · \(queue.count) 首 · 各平台穿插")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                if store.isLoading { ProgressView() }
            }
            HStack(spacing: Theme.Spacing.control) {
                Button {
                    Task { await store.play(shuffled: false) }
                } label: {
                    Label("播放全部", systemImage: "play.fill")
                        .font(Theme.Typography.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 42)
                        .background(Theme.accentGradient, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    Task { await store.play(shuffled: true) }
                } label: {
                    Label("随机播放", systemImage: "shuffle")
                        .font(Theme.Typography.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 18)
                        .frame(height: 42)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }
            TextField("搜索歌曲、歌手或专辑", text: $filter)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// Marks each song with its platform, as the liked-songs page does.
    private static func platforms(_ tracks: [Track]) -> [Int: [AggregateSearch.Hit<Track>]] {
        Dictionary(tracks.map { ($0.id, [.init(provider: $0.provider, item: $0)]) },
                   uniquingKeysWith: { first, _ in first })
    }
}
