import Foundation
import Testing
@testable import CodaCore

@Suite struct AllPlatformFavoritesTests {
    private func track(_ id: Int, name: String, artist: String) -> Track {
        let song = ProviderSong(id: id, name: name, artists: artist, album: "b", coverURL: nil,
                                duration: 200, source: .qq)
        return Track(id: id, song: song, artists: [ArtistRef(id: 0, name: artist)],
                     album: AlbumRef(id: 0, name: "", picUrl: nil))
    }

    @Test func interleavesPlatformsRoundRobin() {
        let a = [track(1, name: "a1", artist: "x"), track(2, name: "a2", artist: "x"),
                 track(3, name: "a3", artist: "x")]
        let b = [track(4, name: "b1", artist: "y"), track(5, name: "b2", artist: "y")]
        let merged = AllPlatformFavoritesStore.interleave(buckets: [a, b], dedupe: true)
        #expect(merged.map(\.id) == [1, 4, 2, 5, 3])
    }

    @Test func dedupeKeepsFirstPlatformCopyOfSameSong() {
        let a = [track(1, name: "Same", artist: "Singer"), track(2, name: "a2", artist: "x")]
        let b = [track(3, name: "same", artist: "singer"), track(4, name: "b2", artist: "y")]
        let merged = AllPlatformFavoritesStore.interleave(buckets: [a, b], dedupe: true)
        #expect(merged.map(\.id) == [1, 2, 4])
        let kept = AllPlatformFavoritesStore.interleave(buckets: [a, b], dedupe: false)
        #expect(kept.map(\.id) == [1, 3, 2, 4])
    }

    @Test func identicalTrackIDsNeverRepeat() {
        let a = [track(1, name: "a1", artist: "x")]
        let b = [track(1, name: "a1", artist: "x")]
        #expect(AllPlatformFavoritesStore.interleave(buckets: [a, b], dedupe: false).count == 1)
        #expect(AllPlatformFavoritesStore.interleave(buckets: [], dedupe: true).isEmpty)
    }
}
