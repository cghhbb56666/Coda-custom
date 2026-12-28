import Foundation
import Testing
@testable import CodaCore

@Suite struct AggregateRoamingTests {
    private func track(_ id: Int, name: String, artist: String) -> Track {
        let song = ProviderSong(id: id, name: name, artists: artist, album: "b", coverURL: nil,
                                duration: 200, source: .qq)
        return Track(id: id, song: song, artists: [ArtistRef(id: 0, name: artist)],
                     album: AlbumRef(id: 0, name: "", picUrl: nil))
    }

    /// Buckets take turns; the same song from two platforms plays once.
    @Test func interleavesAndDeduplicates() {
        let a = [track(1, name: "甲", artist: "x"), track(2, name: "乙", artist: "y")]
        let b = [track(3, name: "甲", artist: "x"), track(4, name: "丙", artist: "z")]
        let merged = AggregateRoamingService.interleaveAndDeduplicate(buckets: [a, b])
        #expect(merged.map(\.id) == [1, 4, 2])
    }

    /// A refill batch avoids everything the session already played.
    @Test func refillAvoidsPlayedSongs() {
        let played = track(1, name: "甲", artist: "x")
        let bucket = [track(9, name: "甲", artist: "x"), track(10, name: "乙", artist: "y")]
        let merged = AggregateRoamingService.interleaveAndDeduplicate(
            buckets: [bucket],
            excludingSignatures: [AggregateRoamingService.normalizedSignature(for: played)])
        #expect(merged.map(\.id) == [10])
    }

    /// The banner subtitle names pools, not just platforms.
    @Test func predictedLabelsNameThePools() {
        for mode in PlatformRoamingMode.allCases {
            let labels = AggregateRoamingService.predictedLabels(for: .netease, mode: mode)
            #expect(!labels.isEmpty)
            #expect(labels.allSatisfy { $0.contains("·") })
        }
    }
}
