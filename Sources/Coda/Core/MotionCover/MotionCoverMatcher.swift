import Foundation

/// Finds the Apple Music release a song belongs to. Motion artwork is made for
/// one release, so the release has to match, not just the song: the wrong
/// moving cover is worse than the right still one.
struct MotionCoverMatcher: Sendable {
    enum Outcome: Equatable, Sendable {
        case video(albumID: String, playlist: URL)
        /// The release was found and has no motion artwork.
        case noVideo
        case unmatched
    }

    /// Album pages opened per song at most.
    static let pageLimit = 4

    /// The search page for a term, and the page of an album. Both throw when
    /// the network fails, which must not be remembered as "no such album".
    let searchPage: @Sendable (String) async throws -> String
    let albumPage: @Sendable (String) async throws -> String
    /// Cover image bytes for fingerprint comparison (Meowlody): after a
    /// text match the candidate cover's hash must agree with the track's
    /// own; a differing or unverifiable cover rejects the candidate.
    var coverData: @Sendable (URL) async -> Data? = { _ in nil }

    func find(_ track: Track) async throws -> Outcome {
        let target = RecordingTarget(track: track)
        guard !target.album.isEmpty, let artist = track.artists.first?.name, !artist.isEmpty else { return .unmatched }
        var opened = Set<String>()
        var matched = false
        let ownCoverURL = Self.ownCoverURL(track)
        var ownFingerprint: UInt64?
        if let ownCoverURL {
            for _ in 0..<2 where ownFingerprint == nil {
                if let data = await coverData(ownCoverURL) {
                    ownFingerprint = CoverFingerprint.hash(imageData: data)
                }
            }
        }
        func coverAgrees(_ album: AppleMusicPage.Album) async -> Bool {
            guard let candidate = album.artworkURL else { return true }
            if let ownCoverURL, CoverFingerprint.sameImageAddress(candidate, ownCoverURL) {
                return true
            }
            var candidateFingerprint: UInt64?
            for _ in 0..<2 where candidateFingerprint == nil {
                if let data = await coverData(candidate) {
                    candidateFingerprint = CoverFingerprint.hash(imageData: data)
                }
            }
            return CoverFingerprint.recheckAgrees(
                ownCoverPresent: ownCoverURL != nil,
                candidateCoverPresent: true,
                ownHash: ownFingerprint,
                candidateHash: candidateFingerprint
            )
        }

        func open(_ ids: [String]) async throws -> Outcome? {
            for id in ids where opened.count < Self.pageLimit && opened.insert(id).inserted {
                try Task.checkCancellation()
                guard let album = AppleMusicPage.album(try await albumPage(id)),
                      Self.accepts(album, track: track, target: target),
                      await coverAgrees(album) else { continue }
                matched = true
                if let playlist = album.tallVideo ?? album.squareVideo { return .video(albumID: album.id, playlist: playlist) }
            }
            return nil
        }

        // By album first: its own page settles both questions at once.
        if let hits = AppleMusicPage.search(try await searchPage("\(track.album.name) \(artist)")) {
            let albums = hits.albums.filter {
                Self.sameRelease($0.title, track.album.name) && RecordingMatcher.creditsMainArtist($0.artists, target: target)
            }
            // "Midnights" before "Midnights (3am Edition)", whose cover differs.
            let exact = albums.filter { Self.exactTitle($0.title, track.album.name) }
            if let found = try await open((exact.isEmpty ? albums : exact).map(\.id)) { return found }
        }
        if matched { return .noVideo }
        // Compilations and albums filed under another artist: by the song.
        if let hits = AppleMusicPage.search(try await searchPage(RecordingTitle.searchKeyword(for: track))) {
            let songs = hits.songs.filter {
                RecordingMatcher.titleMatch($0.title, target: target) != nil
                    && RecordingMatcher.creditsMainArtist($0.artists, target: target)
            }
            if let found = try await open(songs.map(\.albumID)) { return found }
        }
        return matched ? .noVideo : .unmatched
    }

    /// The same release, and the song is on it at the same length.
    static func accepts(_ album: AppleMusicPage.Album, track: Track, target: RecordingTarget) -> Bool {
        guard sameRelease(album.title, track.album.name),
              !variantMismatch(candidateTitle: album.title, candidateAlbum: album.title,
                               ownTitle: track.name, ownAlbum: track.album.name)
        else { return false }
        return album.tracks.contains {
            RecordingMatcher.score(title: $0.title, artists: [$0.artist] + album.artists, album: album.title,
                                   duration: $0.duration, target: target, policy: .playback) != nil
        }
    }

    static func sameRelease(_ lhs: String, _ rhs: String) -> Bool {
        let lhs = RecordingTitle(plainAlbum(lhs)), rhs = RecordingTitle(plainAlbum(rhs))
        return !lhs.base.isEmpty && lhs.base == rhs.base && lhs.versions == rhs.versions
    }

    private static func exactTitle(_ lhs: String, _ rhs: String) -> Bool {
        RecordingMatcher.normalized(plainAlbum(lhs)) == RecordingMatcher.normalized(plainAlbum(rhs))
    }

    /// Apple files singles as "稻香 - Single"; other catalogs use the bare title.
    private static func plainAlbum(_ title: String) -> String {
        title.replacingOccurrences(of: #"\s+-\s+(single|ep)$"#, with: "", options: [.regularExpression, .caseInsensitive])
    }

    static func ownCoverURL(_ track: Track) -> URL? {
        if let pic = track.album.picUrl, let url = URL(string: pic) { return url }
        return track.platformSong?.coverURL
    }

    /// Version-variant markers, normalised (punctuation stripped, so
    /// "Taylor's Version" is "taylorsversion"). A marker present on
    /// exactly one side means different versions of the song.
    static let variantMarkers = [
        "taylorsversion", "remix", "混音", "live", "现场", "演唱会",
        "伴奏", "instrumental", "karaoke", "纯音乐", "cover", "翻唱",
        "粤语版", "国语版", "日语版", "韩语版", "英语版", "台语版",
        "spedup", "slowed", "加速", "减速", "女声版", "男声版",
        "原唱", "demo", "radioedit", "acoustic", "不插电",
    ]

    static func variantMismatch(candidateTitle: String, candidateAlbum: String,
                                ownTitle: String, ownAlbum: String) -> Bool {
        let candidate = normalized(candidateTitle) + "|" + normalized(candidateAlbum)
        let own = normalized(ownTitle) + "|" + normalized(ownAlbum)
        return variantMarkers.contains {
            candidate.contains($0) != own.contains($0)
        }
    }


    // MARK: - Normalisation

    /// Case-, punctuation- and width-insensitive comparison key. Bracketed
    /// suffixes (feat. credits, version tags) are dropped from titles, but
    /// kept distinguishable for albums through `sameRelease` on the full
    /// normalised string.
    static func normalized(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                  locale: nil)
        let kept = folded.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }
        let key = String(String.UnicodeScalarView(kept)).lowercased()
        if !key.isEmpty { return key }
        // Symbol-only titles are real releases (Ed Sheeran "÷", "=",
        // "+"): stripping every symbol made them all equal to empty
        // and unmatchable. Keep the symbols as the key.
        return folded.unicodeScalars
            .filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
            .map(String.init).joined().lowercased()
    }

    /// Artist alias keys. Catalogs credit the same artist differently:
    /// "G.E.M.邓紫棋" vs "邓紫棋" vs "G.E.M.", "冯沁苑(买辣椒也用券)"
    /// vs "冯沁苑", "马也_Crabbit" vs "马也". Full name is always a
    /// key; split parts, bracket contents and a leading Latin/dotted
    /// prefix add aliases. Short fragments are dropped so "G"/"E"/"M"
    /// never match anyone.
    static func artistKeys(_ name: String) -> Set<String> {
        var keys: Set<String> = [normalized(name)]
        var rest = name
        // Bracketed alias: "冯沁苑(买辣椒也用券)" answers to both.
        for open in ["(", "（"] {
            if let range = rest.range(of: open) {
                let inside = String(rest[range.upperBound...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: ")） "))
                let insideKey = normalized(inside)
                if insideKey.count >= 2 { keys.insert(insideKey) }
                rest = String(rest[..<range.lowerBound])
            }
        }
        let baseKey = normalized(rest)
        if baseKey.count >= 2 { keys.insert(baseKey) }
        for separator in ["_", "-", "·", "/", "."] {
            for part in rest.split(separator: Character(separator)) {
                let key = normalized(String(part))
                if key.count >= 2 { keys.insert(key) }
            }
        }
        // Leading Latin prefix glued to a CJK name: "G.E.M.邓紫棋"
        // also answers to "gem", which is how "G.E.M." normalises.
        let prefix = rest.prefix { $0.isASCII && ($0.isLetter || $0 == "." || $0 == " ") }
        if prefix.count < rest.count {
            let key = normalized(String(prefix))
            if key.count >= 2 { keys.insert(key) }
        }
        return keys.filter { !$0.isEmpty }
    }

    static func artistMatches(_ candidate: String, _ main: String) -> Bool {
        !artistKeys(candidate).isDisjoint(with: artistKeys(main))
    }

    /// Title match tolerant of trailing bracketed credits such as
    /// "Song (feat. X)" or "Song（Live）" on either side.
    static func titleMatches(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(baseTitle(lhs)), b = normalized(baseTitle(rhs))
        return !a.isEmpty && a == b
    }

    private static func baseTitle(_ title: String) -> String {
        var result = title
        for open in ["(", "（", "[", "【"] {
            if let range = result.range(of: open) {
                result = String(result[..<range.lowerBound])
            }
        }
        result = result.trimmingCharacters(in: .whitespaces)
        // Bracket-only titles are real songs ("（……小小牧羊人）"):
        // stripping from the first bracket left nothing to match.
        if normalized(result).isEmpty {
            // The title lives inside the brackets, possibly followed
            // by a feat. credit: "(……小小牧羊人) (feat. X)".
            let pairs: [(Character, Character)] = [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")]
            for (open, close) in pairs {
                if let start = title.firstIndex(of: open),
                   let end = title[start...].firstIndex(of: close) {
                    result = String(title[title.index(after: start)..<end])
                    break
                }
            }
            result = result.trimmingCharacters(
                in: CharacterSet(charactersIn: "()（）[]【】…·. "))
        }
        return result
    }

    static func creditsMainArtist(_ artists: [String], track: Track) -> Bool {
        guard let main = track.artists.first?.name, !main.isEmpty else { return false }
        return artists.contains { artistMatches($0, main) }
    }
}
