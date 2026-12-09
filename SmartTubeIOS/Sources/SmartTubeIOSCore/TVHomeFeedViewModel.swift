import Foundation
import Observation
import os

private let tvHomeLog = Logger(subsystem: appSubsystem, category: "TVHome")

// MARK: - TVHomeFeedViewModel
//
// Loads the feeds behind the tvOS Home screen and publishes the composed `HomeFeed`.
// Subscriptions, recommendations and the subscribed channels come first (first paint);
// Shorts, history, playlists and the "Because You Watched" related videos follow. The
// previous feed stays on screen during a refresh until the new first paint is ready.

@MainActor
@Observable
public final class TVHomeFeedViewModel {

    public private(set) var feed = HomeFeed()
    public private(set) var isLoading = false
    /// The last time a load finished its first paint.
    public private(set) var loadedAt: Date?
    public var enabledRows: Set<HomeRowKind> { didSet { recompose() } }
    public var hideShorts: Bool { didSet { recompose() } }
    /// Watched videos whose Because You Watched row the user hid; the next watched videos
    /// take their place.
    public var hiddenRelatedSources: Set<String> {
        didSet {
            guard hiddenRelatedSources != oldValue else { return }
            recompose()
            reloadRelated()
        }
    }

    /// Recommended for You is paged until this many videos survive the subscribed-channel
    /// filter, at most `maxRecommendationPages` pages.
    static let recommendedTarget = 20
    static let maxRecommendationPages = 3
    /// One "load more" fetches until this many more Recommended videos show (two grid
    /// lines), at most `maxFetchesPerLoad` requests.
    static let loadMoreTarget = 8
    static let maxFetchesPerLoad = 4
    /// How many recently watched videos get a "Because You Watched" row.
    nonisolated static let relatedSourceCount = 1
    /// Popular this week (YouTube has no Trending page any more): each topic is searched,
    /// sorted by views. Signed out with no feed, Recommended starts with these; otherwise they are
    /// only used once related videos of the recommendations run out.
    nonisolated static let trendingTopics = ["music", "gaming", "news", "sports", "comedy", "movies", "science"]

    private struct Sources {
        var subscriptions: [Video] = []
        var recommendations: [Video] = []
        var history: [Video] = []
        var related: [HomeFeedInput.Related] = []
        var shorts: [Video] = []
        var playlists: [PlaylistInfo] = []
        var subscribedChannelIDs: Set<String> = []
    }

    private let api: any InnerTubeAPIProtocol
    /// Videos started on this device, newest first, with their progress here. YouTube doesn't
    /// reliably credit the app's playback to the account's history, so Continue Watching
    /// starts with these.
    private let localHistory: @MainActor () async -> [Video]
    private var hasAuthToken = false
    private var authToken: String?
    /// The last load's signed-in requests failed (e.g. an expired token after the TV slept).
    private var lastLoadFailed = false
    private var sources = Sources()
    private var recommendationsToken: String?
    /// Videos whose related videos already went into Recommended (or a Because You Watched
    /// row). YouTube's TV feed ends after a page or two; Recommended then continues with
    /// related videos of recently watched videos, then of the recommendations themselves.
    private var usedRelatedSeeds = Set<String>()
    /// The next of `trendingTopics` to fetch.
    private var nextTrendingTopic = 0
    private var isLoadingMoreRecommended = false
    private var loadTask: Task<Void, Never>?
    private var observerTasks: [Task<Void, Never>] = []

    public init(
        api: any InnerTubeAPIProtocol,
        enabledRows: Set<HomeRowKind> = Set(HomeRowKind.allCases),
        hideShorts: Bool = false,
        hiddenRelatedSources: Set<String> = [],
        localHistory: @escaping @MainActor () async -> [Video] = TVHomeFeedViewModel.deviceHistory
    ) {
        self.api = api
        self.localHistory = localHistory
        self.enabledRows = enabledRows
        self.hideShorts = hideShorts
        self.hiddenRelatedSources = hiddenRelatedSources
        observeFeedHideNotifications()
    }

    // MARK: - Loading

    /// Signs in or out; reloads when the signed-in state changes, and on a token refresh
    /// after a load that failed (the old token had expired).
    public func updateAuthToken(_ token: String?) async {
        let wasSignedIn = hasAuthToken
        let tokenChanged = token != authToken
        hasAuthToken = token != nil
        authToken = token
        await api.setAuthToken(token)
        if hasAuthToken != wasSignedIn || loadedAt == nil || (tokenChanged && lastLoadFailed) { load() }
    }

    public func load() {
        loadTask?.cancel()
        isLoading = true
        let signedIn = hasAuthToken
        let api = self.api
        loadTask = Task {
            // First paint: subscriptions, recommendations, subscribed channels.
            async let subscriptions = signedIn ? Self.subscriptions(api) : []
            async let channelIDs = signedIn ? Self.subscribedChannelIDs(api) : []
            async let recommendations = Self.recommendations(api, token: nil, trendingTopic: Self.trendingTopics[0])
            async let shorts = Self.shorts(api)
            let (subsResult, ids, recs) = await (subscriptions, channelIDs, recommendations)
            guard !Task.isCancelled else { return }
            let subs = subsResult ?? []
            lastLoadFailed = signedIn && subsResult == nil
            var next = Sources()
            next.subscriptions = subs
            next.subscribedChannelIDs = Set(ids)
            next.recommendations = recs.videos
            recommendationsToken = recs.token
            usedRelatedSeeds = []
            nextTrendingTopic = recs.usedTrending ? 1 : 0
            sources = next
            recompose()
            isLoading = false
            loadedAt = Date()
            let newestSubs = subs.prefix(3).map { $0.publishedTimeText ?? "?" }.joined(separator: ", ")
            tvHomeLog.notice(
                "first paint: subs=\(subs.count) (newest: \(newestSubs, privacy: .public)) recs=\(recs.videos.count) subscribedChannels=\(ids.count) failed=\(self.lastLoadFailed)"
            )

            sources.shorts = await shorts
            guard !Task.isCancelled else { return }
            recompose()

            await fillRecommendations()
            guard signedIn, !Task.isCancelled else { return }

            async let history = Self.history(api)
            async let playlists = Self.playlists(api)
            sources.history = Self.merging(local: await localHistory(), account: await history)
            guard !Task.isCancelled else { return }
            recompose()
            sources.related = await Self.related(api, history: sources.history, hidden: hiddenRelatedSources)
            usedRelatedSeeds.formUnion(sources.related.map(\.source.id))
            sources.playlists = await playlists
            guard !Task.isCancelled else { return }
            recompose()
        }
    }

    /// Reloads when the last load is older than `threshold` (default 15 min). The first
    /// load belongs to `updateAuthToken`, which knows whether the user is signed in.
    public func refreshIfStale(threshold: TimeInterval = 15 * 60) {
        guard !isLoading, let loadedAt else { return }
        if Date().timeIntervalSince(loadedAt) > threshold { load() }
    }

    /// Updates Continue Watching after a video was watched (back from the player): this
    /// device's progress first, then the account's history again.
    public func refreshContinueWatching() {
        guard hasAuthToken, loadedAt != nil else { return }
        let api = self.api
        Task {
            let local = await localHistory()
            sources.history = Self.merging(local: local, account: sources.history)
            recompose()
            let account = await Self.history(api)
            guard !account.isEmpty else { return }
            sources.history = Self.merging(local: local, account: account)
            recompose()
        }
    }

    /// This device's history first (newest first), then the account's videos not in it. A
    /// video's progress on this device wins: the account's lags behind or is missing.
    nonisolated static func merging(local: [Video], account: [Video]) -> [Video] {
        let localIDs = Set(local.map(\.id))
        let accountByID = Dictionary(account.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let merged = local.map { video in
            guard let fromAccount = accountByID[video.id] else { return video }
            var merged = fromAccount
            merged.watchProgress = video.watchProgress ?? fromAccount.watchProgress
            return merged
        }
        return merged + account.filter { !localIDs.contains($0.id) }
    }

    /// The default `localHistory`: `LocalWatchHistoryStore`'s videos with their saved
    /// progress from `VideoStateStore` (nil when none is saved, e.g. finished).
    public static func deviceHistory() async -> [Video] {
        var videos: [Video] = []
        for entry in LocalWatchHistoryStore.shared.entries.prefix(localHistoryLimit) {
            var video = entry.video
            video.watchProgress = await VideoStateStore.shared.state(for: video.id)?.watchedFraction
            videos.append(video)
        }
        return videos
    }

    /// How many of this device's recent videos Continue Watching looks at.
    static let localHistoryLimit = 50

    /// Fetches Because You Watched again, so a hidden row's place goes to the next watched video.
    private func reloadRelated() {
        guard hasAuthToken, !sources.history.isEmpty else { return }
        let api = self.api
        let history = sources.history
        let hidden = hiddenRelatedSources
        Task {
            let related = await Self.related(api, history: history, hidden: hidden)
            guard hidden == hiddenRelatedSources else { return }
            sources.related = related
            usedRelatedSeeds.formUnion(related.map(\.source.id))
            recompose()
        }
    }

    /// Called when the Recommended row nears its end.
    public func loadMoreRecommended() {
        guard !isLoadingMoreRecommended, hasMoreRecommendations else { return }
        Task { await loadNextRecommendationPage() }
    }

    private var hasMoreRecommendations: Bool {
        recommendationsToken != nil || nextRelatedSeed() != nil || nextTrendingTopic < Self.trendingTopics.count
    }

    private var visibleRecommendedCount: Int { feed.rows.first { $0.kind == .recommended }?.videos.count ?? 0 }

    /// The next recommendation to fetch related videos for. Not watch history: that is what
    /// Because You Watched is for.
    private func nextRelatedSeed() -> Video? {
        sources.recommendations.first {
            !$0.isShort && !usedRelatedSeeds.contains($0.id) && !hiddenRelatedSources.contains($0.id)
        }
    }

    public func cancel() {
        loadTask?.cancel()
        observerTasks.forEach { $0.cancel() }
    }

    // MARK: - Composition

    private func recompose() {
        var rows = enabledRows
        if hideShorts { rows.remove(.shorts) }
        feed = HomeFeedComposer.compose(
            HomeFeedInput(
                subscriptions: sources.subscriptions,
                recommendations: sources.recommendations,
                history: sources.history,
                related: sources.related,
                shorts: hideShorts ? [] : sources.shorts,
                playlists: sources.playlists,
                subscribedChannelIDs: sources.subscribedChannelIDs,
                isSignedIn: hasAuthToken,
                enabledRows: rows,
                hiddenRelatedSources: hiddenRelatedSources))
    }

    /// Pages recommendations until enough survive the subscribed-channel filter.
    private func fillRecommendations() async {
        var pages = 1
        while pages < Self.maxRecommendationPages, recommendationsToken != nil, !Task.isCancelled {
            guard visibleRecommendedCount < Self.recommendedTarget else { return }
            await loadNextRecommendationPage()
            pages += 1
        }
    }

    /// Fetches until two more grid lines show: YouTube's next page while there is one, then
    /// related videos. A fetch whose videos are all filtered out doesn't end paging (no new
    /// card would appear to ask for more).
    private func loadNextRecommendationPage() async {
        guard !isLoadingMoreRecommended else { return }
        isLoadingMoreRecommended = true
        defer { isLoadingMoreRecommended = false }
        let before = visibleRecommendedCount
        for _ in 0..<Self.maxFetchesPerLoad where !Task.isCancelled {
            let videos: [Video]
            let source: String
            let hasTrending = nextTrendingTopic < Self.trendingTopics.count
            if let token = recommendationsToken {
                let page = await Self.recommendations(api, token: token, trendingTopic: nil)
                recommendationsToken = page.token
                videos = page.videos
                source = "feed page"
            } else if let seed = nextRelatedSeed() {
                // Related videos of the recommendations come first: they follow the viewer's
                // taste. Trending (most viewed this week, worldwide) is only a last resort.
                usedRelatedSeeds.insert(seed.id)
                videos = (try? await api.fetchNextInfo(videoId: seed.id).relatedVideos) ?? []
                source = "related"
            } else if hasTrending {
                let topic = Self.trendingTopics[nextTrendingTopic]
                nextTrendingTopic += 1
                videos = await Self.trending(api, topic: topic)
                source = "trending \(topic)"
            } else {
                break
            }
            let known = Set(sources.recommendations.map(\.id))
            sources.recommendations += videos.filter { !known.contains($0.id) }
            recompose()
            tvHomeLog.notice(
                "recommendations \(source, privacy: .public): \(videos.count) videos, visible=\(self.visibleRecommendedCount)"
            )
            if visibleRecommendedCount >= before + Self.loadMoreTarget { break }
        }
    }

    // MARK: - Feed hiding ("Not interested", "Don't recommend channel")

    private func observeFeedHideNotifications() {
        observerTasks.append(
            Task { [weak self] in
                for await note in NotificationCenter.default.notifications(named: .hideVideoFromFeed) {
                    guard let self, let id = note.userInfo?["videoId"] as? String else { continue }
                    self.remove { $0.id == id }
                }
            })
        observerTasks.append(
            Task { [weak self] in
                for await note in NotificationCenter.default.notifications(named: .hideChannelFromFeed) {
                    guard let self, let id = note.userInfo?["channelId"] as? String else { continue }
                    self.remove { $0.channelId == id }
                }
            })
    }

    private func remove(where shouldRemove: (Video) -> Bool) {
        sources.subscriptions.removeAll(where: shouldRemove)
        sources.recommendations.removeAll(where: shouldRemove)
        sources.history.removeAll(where: shouldRemove)
        sources.shorts.removeAll(where: shouldRemove)
        sources.related = sources.related.map {
            HomeFeedInput.Related(source: $0.source, videos: $0.videos.filter { !shouldRemove($0) })
        }
        recompose()
    }

    // MARK: - Fetching (nonisolated so requests overlap)

    /// `nil` when the request failed.
    nonisolated private static func subscriptions(_ api: any InnerTubeAPIProtocol) async -> [Video]? {
        do { return try await api.fetchSubscriptions().videos } catch {
            tvHomeLog.error("subscriptions failed: \(error.localizedDescription)")
            return nil
        }
    }

    nonisolated private static func subscribedChannelIDs(_ api: any InnerTubeAPIProtocol) async -> [String] {
        do { return try await api.fetchSubscribedChannels().map(\.id) } catch {
            tvHomeLog.error("subscribed channels failed: \(error.localizedDescription)")
            return []
        }
    }

    struct RecommendationsPage: Sendable {
        var videos: [Video]
        var token: String?
        /// The page is a trending topic's (YouTube's feed was empty).
        var usedTrending = false
    }

    /// YouTube's home feed. When it's empty (signed out, or no watch history yet), the
    /// `trendingTopic` page instead (`usedTrending`).
    nonisolated private static func recommendations(
        _ api: any InnerTubeAPIProtocol, token: String?, trendingTopic: String?
    ) async -> RecommendationsPage {
        do {
            let rows = try await api.fetchHomeRows(continuationToken: token)
            var seen = Set<String>()
            let videos = rows.flatMap(\.videos).filter { seen.insert($0.id).inserted }
            let next = rows.last(where: { $0.nextPageToken != nil })?.nextPageToken
            if videos.isEmpty, let trendingTopic {
                return RecommendationsPage(videos: await trending(api, topic: trendingTopic), usedTrending: true)
            }
            return RecommendationsPage(videos: videos, token: next)
        } catch {
            tvHomeLog.error("recommendations failed: \(error.localizedDescription)")
            return RecommendationsPage(videos: [])
        }
    }

    /// This week's most viewed videos about `topic`.
    nonisolated private static func trending(_ api: any InnerTubeAPIProtocol, topic: String) async -> [Video] {
        var filter = SearchFilter()
        filter.sortOrder = .viewCount
        filter.uploadDate = .thisWeek
        filter.type = .video
        do {
            return try await api.search(query: topic, continuationToken: nil, filter: filter).videos
        } catch {
            tvHomeLog.error("trending \(topic, privacy: .public) failed: \(error.localizedDescription)")
            return []
        }
    }

    nonisolated private static func shorts(_ api: any InnerTubeAPIProtocol) async -> [Video] {
        (try? await api.fetchShorts().videos) ?? []
    }

    nonisolated private static func history(_ api: any InnerTubeAPIProtocol) async -> [Video] {
        (try? await api.fetchHistory().videos) ?? []
    }

    nonisolated private static func playlists(_ api: any InnerTubeAPIProtocol) async -> [PlaylistInfo] {
        (try? await api.fetchUserPlaylists()) ?? []
    }

    /// Related videos of the most recently watched distinct videos, in history order,
    /// skipping the ones whose row the user hid.
    nonisolated private static func related(
        _ api: any InnerTubeAPIProtocol, history: [Video], hidden: Set<String>
    ) async -> [HomeFeedInput.Related] {
        var seen = hidden
        let sourcesToUse = history.filter { !$0.isShort && seen.insert($0.id).inserted }
            .prefix(relatedSourceCount)
        return await withTaskGroup(of: (Int, HomeFeedInput.Related?).self) { group in
            for (index, source) in sourcesToUse.enumerated() {
                group.addTask {
                    let videos = (try? await api.fetchNextInfo(videoId: source.id).relatedVideos) ?? []
                    return (index, videos.isEmpty ? nil : HomeFeedInput.Related(source: source, videos: videos))
                }
            }
            var results: [(Int, HomeFeedInput.Related)] = []
            for await (index, related) in group {
                if let related { results.append((index, related)) }
            }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}
