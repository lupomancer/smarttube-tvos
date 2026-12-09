import Foundation
import Testing

@testable import SmartTubeIOSCore

// MARK: - TVHomeFeedViewModelTests

@Suite("tvOS Home feed view model")
@MainActor
struct TVHomeFeedViewModelTests {

    private func video(
        _ id: String, channel: String = "other", short: Bool = false, progress: Double? = nil
    )
        -> Video
    {
        Video(
            id: id, title: id, channelTitle: channel, channelId: channel, isShort: short, watchProgress: progress)
    }

    /// The mock answers synchronously, so yielding lets every queued task finish.
    private func settle(until condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { await Task.yield() }
    }

    private func signedInMock() -> MockInnerTubeAPI {
        let mock = MockInnerTubeAPI()
        mock.subscriptionsResult = VideoGroup(title: "Subs", videos: (1...6).map { video("s\($0)", channel: "sub") })
        mock.homeRowsResult = [
            VideoGroup(title: "Home", videos: [video("r-sub", channel: "sub")] + (1...6).map { video("r\($0)") })
        ]
        mock.channelsResult = [Channel(id: "sub", title: "Sub")]
        mock.shortsResult = VideoGroup(title: "Shorts", videos: [video("x1", short: true)])
        mock.historyResult = VideoGroup(title: "History", videos: [video("h1", progress: 0.5)])
        mock.relatedResults = ["h1": [video("rel1"), video("rel-sub", channel: "sub")]]
        mock.playlistsResult = [PlaylistInfo(id: "WL", title: "Watch Later")]
        return mock
    }

    @Test("Signed in: every row appears; subscribed channels stay out of Because You Watched only")
    func signedInRows() async {
        let mock = signedInMock()
        let vm = TVHomeFeedViewModel(api: mock, localHistory: { [] })
        defer { vm.cancel() }
        await vm.updateAuthToken("token")
        await settle { vm.feed.rows.contains { $0.kind == .playlists } }

        #expect(
            vm.feed.rows.map(\.kind) == [
                .continueWatching, .subscriptions, .becauseYouWatched, .shorts, .playlists, .recommended,
            ])
        let related = vm.feed.rows.filter { $0.kind == .becauseYouWatched }.flatMap(\.videos).map(\.id)
        #expect(!related.contains("rel-sub"))
        let shown = vm.feed.featured.map(\.video.id) + vm.feed.rows.flatMap(\.videos).map(\.id)
        #expect(shown.contains("r-sub"))
        #expect(vm.feed.featured.count == 5)
        #expect(vm.loadedAt != nil)
    }

    @Test("Signed out: no personal requests, only recommendations and Shorts")
    func signedOut() async {
        let mock = signedInMock()
        let vm = TVHomeFeedViewModel(api: mock, localHistory: { [] })
        defer { vm.cancel() }
        await vm.updateAuthToken(nil)
        await settle { vm.feed.rows.contains { $0.kind == .shorts } }

        let methods = Set(mock.calls.map(\.method))
        #expect(!methods.contains("fetchSubscriptions"))
        #expect(!methods.contains("fetchHistory"))
        #expect(vm.feed.rows.map(\.kind) == [.shorts, .recommended])
    }

    @Test("Hide Shorts removes the Shorts row")
    func hideShorts() async {
        let vm = TVHomeFeedViewModel(api: signedInMock(), hideShorts: true, localHistory: { [] })
        defer { vm.cancel() }
        await vm.updateAuthToken("token")
        await settle { vm.feed.rows.contains { $0.kind == .playlists } }

        #expect(!vm.feed.rows.contains { $0.kind == .shorts })
    }

    @Test("Not interested removes the video from the page")
    func hideVideo() async {
        let vm = TVHomeFeedViewModel(api: signedInMock(), localHistory: { [] })
        defer { vm.cancel() }
        await vm.updateAuthToken("token")
        await settle { vm.feed.rows.contains { $0.kind == .playlists } }

        NotificationCenter.default.post(name: .hideVideoFromFeed, object: nil, userInfo: ["videoId": "s6"])
        await settle { !vm.feed.rows.flatMap(\.videos).contains { $0.id == "s6" } }

        let ids = vm.feed.featured.map(\.video.id) + vm.feed.rows.flatMap(\.videos).map(\.id)
        #expect(!ids.contains("s6"))
    }

    @Test("A refreshed token reloads Home after a load that failed with the expired one")
    func reloadAfterFailedLoad() async {
        let mock = signedInMock()
        mock.errorToThrow = APIError.httpError(401)
        let vm = TVHomeFeedViewModel(api: mock, localHistory: { [] })
        defer { vm.cancel() }
        await vm.updateAuthToken("expired")
        await settle { vm.loadedAt != nil }
        #expect(!vm.feed.rows.contains { $0.kind == .subscriptions })

        mock.errorToThrow = nil
        await vm.updateAuthToken("fresh")
        await settle { vm.feed.rows.contains { $0.kind == .subscriptions } }
        #expect(vm.feed.rows.contains { $0.kind == .subscriptions })
    }

    @Test("A routine token refresh after a good load doesn't reload Home")
    func noReloadOnRoutineRefresh() async {
        let mock = signedInMock()
        let vm = TVHomeFeedViewModel(api: mock, localHistory: { [] })
        defer { vm.cancel() }
        await vm.updateAuthToken("token")
        await settle { vm.feed.rows.contains { $0.kind == .playlists } }

        await vm.updateAuthToken("token2")
        await settle { false }
        #expect(mock.calls.filter { $0.method == "fetchSubscriptions" }.count == 1)
    }

    @Test("Hiding a because-you-watched row brings in the next watched video")
    func hideRelatedRow() async {
        let mock = signedInMock()
        mock.historyResult = VideoGroup(
            title: "History", videos: [video("h1", progress: 0.5), video("h2"), video("h3")])
        mock.relatedResults = ["h1": [video("a")], "h2": [video("b")], "h3": [video("c")]]
        let vm = TVHomeFeedViewModel(api: mock, localHistory: { [] })
        defer { vm.cancel() }
        await vm.updateAuthToken("token")
        let sources = { vm.feed.rows.compactMap(\.relatedSourceID) }
        await settle { sources() == ["h1"] }
        #expect(sources() == ["h1"])

        vm.hiddenRelatedSources = ["h1"]
        await settle { sources() == ["h2"] }
        #expect(sources() == ["h2"])
    }

    @Test("When YouTube's feed ends, Recommended continues with related videos, not trending")
    func recommendedContinuesWithRelatedBeforeTrending() async {
        let mock = signedInMock()
        mock.searchResult = VideoGroup(title: "Trending", videos: (1...10).map { video("t\($0)") })
        mock.relatedResults["r-sub"] = (1...10).map { video("more\($0)") }
        let vm = TVHomeFeedViewModel(api: mock, localHistory: { [] })
        defer { vm.cancel() }
        await vm.updateAuthToken("token")
        await settle { vm.feed.rows.contains { $0.kind == .playlists } }
        let recommended = { vm.feed.rows.first { $0.kind == .recommended }?.videos.map(\.id) ?? [] }
        let before = recommended()

        // Related videos of the first recommendation (not of watch history) come first.
        vm.loadMoreRecommended()
        await settle { recommended().count > before.count }
        #expect(Array(recommended().dropFirst(before.count)).prefix(10) == ArraySlice((1...10).map { "more\($0)" }))
        #expect(!recommended().contains("t1"))
    }

    @Test("A fetch that adds nothing visible doesn't stop paging")
    func emptyFetchKeepsPaging() async {
        let mock = signedInMock()
        mock.relatedResults["r-sub"] = [video("r2")]  // already shown
        mock.relatedResults["r1"] = (1...8).map { video("next\($0)") }
        let vm = TVHomeFeedViewModel(api: mock, localHistory: { [] })
        defer { vm.cancel() }
        await vm.updateAuthToken("token")
        await settle { vm.feed.rows.contains { $0.kind == .playlists } }
        let recommended = { vm.feed.rows.first { $0.kind == .recommended }?.videos.map(\.id) ?? [] }

        // Related of r-sub (nothing new), then related of r1.
        vm.loadMoreRecommended()
        await settle { recommended().contains("next8") }

        #expect(recommended().contains("next8"))
    }

    @Test("Continue Watching starts with this device's videos and their progress here")
    func continueWatchingUsesDeviceHistory() async {
        let mock = signedInMock()
        mock.historyResult = VideoGroup(
            title: "History", videos: [video("acc1", progress: 0.4), video("both", progress: 0.1)])
        let local = [video("dev1", progress: 0.5), video("both", progress: 0.6)]
        let vm = TVHomeFeedViewModel(api: mock, localHistory: { local })
        defer { vm.cancel() }
        await vm.updateAuthToken("token")
        let continueWatching = { vm.feed.rows.first { $0.kind == .continueWatching }?.videos ?? [] }
        await settle { continueWatching().count == 3 }

        #expect(continueWatching().map(\.id) == ["dev1", "both", "acc1"])
        #expect(continueWatching().first { $0.id == "both" }?.watchProgress == 0.6)
    }

    @Test("Merging keeps the account's progress when this device has none")
    func mergingFallsBackToAccountProgress() {
        let merged = TVHomeFeedViewModel.merging(
            local: [video("a")], account: [video("a", progress: 0.3), video("b", progress: 0.2)])
        #expect(merged.map(\.id) == ["a", "b"])
        #expect(merged.first?.watchProgress == 0.3)
    }
}
