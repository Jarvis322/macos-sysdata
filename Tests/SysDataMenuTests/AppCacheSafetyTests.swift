import Testing
@testable import SysDataMenu

@Suite struct AppCacheSafetyTests {
    /// Spotify keeps downloaded songs in the same folder as its streamed
    /// cache, so emptying it is not something to do without asking (#32).
    @Test func spotifyDownloadsAreNotOfferedAsSafe() throws {
        let spotify = try #require(AppCacheProbe.entries.first { $0.id == "spotify" })
        #expect(spotify.safety == .review)
    }
}
