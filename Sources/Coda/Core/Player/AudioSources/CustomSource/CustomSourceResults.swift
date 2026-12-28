import Foundation

/// What one script answered for one platform and tier of a song, kept in
/// memory for every reader: playback, prefetch, the queue's scoring, the
/// 音源优选 page and the download picker all look here first and write back
/// what they asked, so a request is never sent twice for the same answer and
/// the page opens without asking anything.
///
/// Addresses are not written to disk: they expire within minutes and carry
/// the server's signature. Which script, platform and tier last served a
/// song is: that pin (never the address) persists, so the next play of the
/// song asks its proven source first.
@MainActor
final class CustomSourceResults: ObservableObject {
    static let shared = CustomSourceResults()

    /// How long an address is reused when it names no expiry of its own.
    nonisolated static let addressLifetime: TimeInterval = 10 * 60
    /// How long a failure is believed.
    nonisolated static let failureLifetime: TimeInterval = 10 * 60
    /// How long a song's proven source is remembered across launches.
    nonisolated static let chosenLifetime: TimeInterval = 90 * 24 * 3600
    /// Records kept at most; the least recently used go first.
    nonisolated static let capacity = 500
    /// Songs whose proven source is kept at most; the oldest go first.
    nonisolated static let chosenCapacity = 2000

    /// A found address, with what its first bytes said.
    struct Found: Sendable, Equatable {
        var stream: AudioSourceStream
        var byteCount: Int64? = nil
        var format: OfflineAudioFormat? = nil
        /// The first bytes arrived, even when they told no tier.
        var reached = false
        /// Seconds from asking the script to the first audio bytes.
        var elapsed: TimeInterval
    }

    enum Outcome: Sendable, Equatable {
        case found(Found)
        case failed(String)
    }

    private struct Key: Hashable {
        let song: String
        let sourceID: String
        let platform: String
        let token: String
    }

    private struct Record {
        var outcome: Outcome
        var expiry: Date
        var lastAccess: Date
    }

    private static let everyTier = "*"

    /// Changes whenever a record is added or dropped, for pages to refresh.
    @Published private(set) var revision = 0

    private var records: [Key: Record] = [:]
    /// Addresses that would not play: skipped until they expire.
    private var unplayable: [Key: Date] = [:]
    /// The pin each song last played from, tried first next time.
    private var chosen: [String: (pin: CustomSourcePin, at: Date)] = [:]
    private let chosenFileURL: URL?

    private struct StoredChoice: Codable {
        var pin: CustomSourcePin
        var at: Date
    }

    /// - Parameter chosenFileURL: nil keeps the proven sources in memory
    ///   only (tests).
    init(chosenFileURL: URL? = CodaDirectories.applicationSupport("CustomSources")
        .appendingPathComponent("chosen-sources.json")) {
        self.chosenFileURL = chosenFileURL
        if let chosenFileURL, let data = try? Data(contentsOf: chosenFileURL),
           let stored = try? JSONDecoder().decode([String: StoredChoice].self, from: data) {
            let cutoff = Date().addingTimeInterval(-Self.chosenLifetime)
            chosen = stored.filter { $0.value.at > cutoff }
                .mapValues { (pin: $0.pin, at: $0.at) }
        }
    }

    private func saveChosen() {
        guard let chosenFileURL else { return }
        let snapshot = chosen.mapValues { StoredChoice(pin: $0.pin, at: $0.at) }
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: chosenFileURL, options: .atomic)
            }
        }
    }

    nonisolated static func song(_ query: AudioSourceQuery) -> String {
        "\(query.title)|\(query.artists.joined(separator: "/"))|\(query.durationMS / 1000)"
    }

    private static func key(_ query: AudioSourceQuery, _ pin: CustomSourcePin, token: String? = nil) -> Key {
        Key(song: song(query), sourceID: pin.sourceID, platform: pin.platform, token: token ?? pin.token)
    }

    // MARK: - Reading

    /// The fresh answer for one script, platform and tier, if there is one.
    func outcome(_ query: AudioSourceQuery, _ pin: CustomSourcePin) -> Outcome? {
        let key = Self.key(query, pin)
        guard var record = records[key] else { return nil }
        let now = Date()
        guard record.expiry > now else {
            records[key] = nil
            return nil
        }
        record.lastAccess = now
        records[key] = record
        return record.outcome
    }

    /// The fresh address for a pin, unless it has since failed to play.
    func found(_ query: AudioSourceQuery, _ pin: CustomSourcePin) -> Found? {
        guard !hasFailedPlaying(query, pin), case .found(let found)? = outcome(query, pin) else { return nil }
        return found
    }

    /// The pin the song last played from: its proven script, platform and
    /// tier, remembered across launches (the address itself is not).
    func lastChosen(_ query: AudioSourceQuery) -> CustomSourcePin? {
        guard let entry = chosen[Self.song(query)],
              Date().timeIntervalSince(entry.at) < Self.chosenLifetime else { return nil }
        return entry.pin
    }

    func hasFailedPlaying(_ query: AudioSourceQuery, _ pin: CustomSourcePin) -> Bool {
        let now = Date()
        return [pin.token, Self.everyTier].contains { token in
            let key = Self.key(query, pin, token: token)
            guard let date = unplayable[key] else { return false }
            if now.timeIntervalSince(date) > Self.failureLifetime {
                unplayable[key] = nil
                return false
            }
            return true
        }
    }

    // MARK: - Writing

    func record(_ query: AudioSourceQuery, _ pin: CustomSourcePin, _ outcome: Outcome) {
        let now = Date()
        let expiry: Date
        switch outcome {
        case .found(let found): expiry = Self.expiry(of: found.stream.url, now: now)
        case .failed: expiry = now.addingTimeInterval(Self.failureLifetime)
        }
        records[Self.key(query, pin)] = Record(outcome: outcome, expiry: expiry, lastAccess: now)
        trim(now: now)
        revision &+= 1
    }

    /// The pin a song is playing from.
    func choose(_ query: AudioSourceQuery, _ pin: CustomSourcePin) {
        chosen[Self.song(query)] = (pin, Date())
        if chosen.count > Self.chosenCapacity {
            let cutoff = Date().addingTimeInterval(-Self.chosenLifetime)
            chosen = chosen.filter { $0.value.at > cutoff }
            if chosen.count > Self.chosenCapacity {
                let excess = chosen.count - Self.chosenCapacity
                for song in chosen.sorted(by: { $0.value.at < $1.value.at }).prefix(excess).map(\.key) {
                    chosen[song] = nil
                }
            }
        }
        saveChosen()
    }

    /// The address stopped working (an expired link, say): asked again next time.
    func invalidate(_ query: AudioSourceQuery, _ pin: CustomSourcePin) {
        guard records.removeValue(forKey: Self.key(query, pin)) != nil else { return }
        revision &+= 1
    }

    /// The address would not play: that tier — or, for a file the player
    /// cannot read, every tier of that script on that platform — is skipped
    /// for a while, so the next lookup steps down or moves on.
    func markUnplayable(_ query: AudioSourceQuery, _ pin: CustomSourcePin, wholePlatform: Bool = false) {
        let now = Date()
        unplayable[Self.key(query, pin, token: wholePlatform ? Self.everyTier : nil)] = now
        let song = Self.song(query)
        records = records.filter { key, _ in
            !(key.song == song && key.sourceID == pin.sourceID && key.platform == pin.platform
              && (wholePlatform || key.token == pin.token))
        }
        if chosen[song]?.pin == pin { chosen[song] = nil; saveChosen() }
        if unplayable.count > Self.capacity {
            unplayable = unplayable.filter { now.timeIntervalSince($0.value) < Self.failureLifetime }
        }
        revision &+= 1
    }

    private func trim(now: Date) {
        guard records.count > Self.capacity else { return }
        records = records.filter { $0.value.expiry > now }
        guard records.count > Self.capacity else { return }
        let excess = records.count - Self.capacity
        for key in records.sorted(by: { $0.value.lastAccess < $1.value.lastAccess }).prefix(excess).map(\.key) {
            records[key] = nil
        }
    }

    // MARK: - Expiry

    /// When a signed address stops working: the expiry it names, a little
    /// early, when that comes before the usual lifetime.
    nonisolated static func expiry(of url: URL, now: Date = Date()) -> Date {
        let usual = now.addingTimeInterval(addressLifetime)
        let names: Set<String> = ["expire", "expires", "expiry", "expiretime", "expire_time", "e", "x-expires", "deadline"]
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        for item in items where names.contains(item.name.lowercased()) {
            guard let value = item.value.flatMap(Double.init) else { continue }
            // Seconds or milliseconds since 1970, within the next day.
            let seconds = value > 10_000_000_000 ? value / 1000 : value
            let date = Date(timeIntervalSince1970: seconds)
            guard date > now, date < now.addingTimeInterval(24 * 3600) else { continue }
            return min(usual, date.addingTimeInterval(-30))
        }
        return usual
    }
}
