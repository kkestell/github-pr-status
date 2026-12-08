import Combine
import Foundation

@MainActor
final class ReviewMonitor: ObservableObject {
    private static let refreshInterval: UInt64 = 15 * 60 * 1_000_000_000
    private static let mergeabilityRetryDelay: UInt64 = 10 * 1_000_000_000

    @Published private(set) var awaitingReview: [PullRequestSummary] = []
    @Published private(set) var authored: [PullRequestSummary] = []
    @Published private(set) var recentlyReviewed: [PullRequestSummary] = []
    @Published private(set) var recentlyMerged: [PullRequestSummary] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var updatingBranchIDs: Set<String> = []
    @Published private(set) var errorMessage: String?

    var onPullRequestsChanged: ((Int) -> Void)?

    private var ignoredIDs: Set<String> = []
    private var pollTask: Task<Void, Never>?
    private var mergeabilityRetryTask: Task<Void, Never>?
    private var githubToken: String?

    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()

                do {
                    try await Task.sleep(nanoseconds: Self.refreshInterval)
                } catch {
                    break
                }
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        mergeabilityRetryTask?.cancel()
    }

    func refreshNow() {
        Task {
            await refresh()
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }

        isRefreshing = true
        errorMessage = nil

        do {
            let token = try await resolveToken()
            let fetchedPullRequests = try await GitHubService.fetchPullRequests(token: token)
            apply(fetchedPullRequests)
            scheduleMergeabilityRetryIfNeeded(for: fetchedPullRequests)
        } catch {
            awaitingReview = []
            authored = []
            recentlyReviewed = []
            recentlyMerged = []
            errorMessage = error.localizedDescription
            onPullRequestsChanged?(0)
        }

        isRefreshing = false
    }

    func ignore(_ pullRequest: PullRequestSummary) {
        ignoredIDs.insert(pullRequest.id)
        awaitingReview.removeAll { $0.id == pullRequest.id }
        authored.removeAll { $0.id == pullRequest.id }
        onPullRequestsChanged?(awaitingReview.count)
    }

    func updateBranch(_ pullRequest: PullRequestSummary) async throws {
        guard !updatingBranchIDs.contains(pullRequest.id) else { return }

        updatingBranchIDs.insert(pullRequest.id)
        defer { updatingBranchIDs.remove(pullRequest.id) }

        let token = try await resolveToken()
        try await GitHubService.updateBranch(token: token, pullRequest: pullRequest)
        await refresh()
    }

    /// Refetches once when GitHub hasn't finished computing whether a PR has conflicts.
    private func scheduleMergeabilityRetryIfNeeded(for fetchedPullRequests: PullRequestLists) {
        guard mergeabilityRetryTask == nil,
              fetchedPullRequests.authored.contains(where: { $0.status?.isMergeabilityPending == true }) else {
            return
        }

        mergeabilityRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.mergeabilityRetryDelay)
            guard !Task.isCancelled, let self else { return }
            await self.refresh()
            self.mergeabilityRetryTask = nil
        }
    }

    private func apply(_ fetchedPullRequests: PullRequestLists) {
        let fetchedIDs = Set(
            (fetchedPullRequests.awaitingReview + fetchedPullRequests.authored).map(\.id)
        )
        ignoredIDs.formIntersection(fetchedIDs)

        awaitingReview = fetchedPullRequests.awaitingReview
            .filter { !ignoredIDs.contains($0.id) }
            .sorted { first, second in
                switch (first.reviewRequestedAt, second.reviewRequestedAt) {
                case let (firstDate?, secondDate?):
                    if firstDate != secondDate {
                        return firstDate > secondDate
                    }
                case (.some, nil):
                    return true
                case (nil, .some):
                    return false
                case (nil, nil):
                    break
                }

                if first.repositoryName != second.repositoryName {
                    return first.repositoryName < second.repositoryName
                }
                return first.number < second.number
            }

        authored = fetchedPullRequests.authored
            .filter { !ignoredIDs.contains($0.id) }
            .sorted { first, second in
                let firstRank = Self.authoredSortRank(first.status)
                let secondRank = Self.authoredSortRank(second.status)
                if firstRank != secondRank {
                    return firstRank < secondRank
                }
                return (first.createdAt ?? .distantPast) > (second.createdAt ?? .distantPast)
            }

        recentlyReviewed = fetchedPullRequests.recentlyReviewed
        recentlyMerged = fetchedPullRequests.recentlyMerged

        onPullRequestsChanged?(awaitingReview.count)
    }

    /// Orders your own pull requests: needs your attention, ready to merge, waiting on others, drafts.
    private static func authoredSortRank(_ status: PullRequestStatus?) -> Int {
        guard let status else { return 2 }

        if status.review == .draft {
            return 3
        }
        if status.needsAction {
            return 0
        }
        if status.review == .approved {
            return 1
        }
        return 2
    }

    private func resolveToken() async throws -> String {
        if let githubToken {
            return githubToken
        }

        guard let token = await GitHubTokenProvider.resolve() else {
            throw GitHubServiceError.missingToken
        }

        githubToken = token
        return token
    }
}
