import Foundation

struct PullRequestSummary: Identifiable {
    let id: String
    let number: Int
    let title: String
    let url: URL
    let repositoryName: String
    let reviewRequestedAt: Date?
    let createdAt: Date?
    let reviewedAt: Date?
    let mergedAt: Date?
    let additions: Int
    let deletions: Int
    let headRefOid: String?
    let status: PullRequestStatus?

    var repositoryShortName: String {
        let parts = repositoryName.split(separator: "/", maxSplits: 1)
        return parts.count == 2 ? String(parts[1]) : repositoryName
    }
}

struct PullRequestStatus: Equatable {
    enum Review: Equatable {
        case draft
        case noReviewers
        case awaitingReview
        case reviewed
        case changesRequested
        case approved
    }

    let review: Review
    let hasConflicts: Bool
    let isOutOfDate: Bool
    let hasFailingChecks: Bool
    /// GitHub computes mergeability lazily, so a fresh fetch can report it as unknown.
    let isMergeabilityPending: Bool

    var needsAction: Bool {
        review == .changesRequested || hasConflicts || isOutOfDate || hasFailingChecks
    }
}

struct PullRequestLists {
    let awaitingReview: [PullRequestSummary]
    let authored: [PullRequestSummary]
    let recentlyReviewed: [PullRequestSummary]
    let recentlyMerged: [PullRequestSummary]
}

enum GitHubServiceError: LocalizedError {
    case missingToken
    case invalidResponse
    case http(Int)
    case api(String)

    var errorDescription: String? {
        switch self {
        case .missingToken:
            return "No token found. Run `gh auth login`, or set GITHUB_TOKEN."
        case .invalidResponse:
            return "GitHub returned an invalid response."
        case .http(let statusCode):
            return "GitHub API returned HTTP \(statusCode)."
        case .api(let message):
            return "GitHub API error: \(message)"
        }
    }
}

enum GitHubTokenProvider {
    static func resolve() async -> String? {
        for key in ["GITHUB_TOKEN", "GH_TOKEN"] {
            if let token = ProcessInfo.processInfo.environment[key]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !token.isEmpty {
                return token
            }
        }

        return await tokenFromGH()
    }

    private static func tokenFromGH() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: readTokenFromGH())
            }
        }
    }

    private static func readTokenFromGH() -> String? {
        let process = Process()
        let output = Pipe()

        let commonGHCliPaths = [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
        ]

        if let ghPath = commonGHCliPaths.first(where: FileManager.default.isExecutableFile) {
            process.executableURL = URL(fileURLWithPath: ghPath)
            process.arguments = ["auth", "token", "--hostname", "github.com"]
        } else {
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", "gh auth token --hostname github.com"]
        }

        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            guard process.terminationStatus == 0,
                  let token = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty else {
                return nil
            }

            return token
        } catch {
            return nil
        }
    }
}

enum GitHubService {
    private static let endpoint = URL(string: "https://api.github.com/graphql")!
    private static let recentLimit = 5

    private static let pullRequestsQuery = """
    query PullRequests(
      $awaitingReviewQuery: String!,
      $authoredQuery: String!,
      $reviewedQuery: String!,
      $mergedQuery: String!
    ) {
      viewer {
        login
      }
      awaitingReview: search(query: $awaitingReviewQuery, type: ISSUE, first: 100) {
        nodes {
          ... on PullRequest {
            id
            number
            title
            url
            additions
            deletions
            repository {
              nameWithOwner
            }
            reviewRequests(first: 50) {
              nodes {
                requestedReviewer {
                  ... on User {
                    login
                  }
                  ... on Team {
                    slug
                    organization {
                      login
                    }
                  }
                }
              }
            }
            timelineItems(itemTypes: [REVIEW_REQUESTED_EVENT], last: 50) {
              nodes {
                ... on ReviewRequestedEvent {
                  createdAt
                  requestedReviewer {
                    ... on User {
                      login
                    }
                    ... on Team {
                      slug
                      organization {
                        login
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
      authored: search(query: $authoredQuery, type: ISSUE, first: 100) {
        nodes {
          ... on PullRequest {
            id
            number
            title
            url
            additions
            deletions
            createdAt
            isDraft
            reviewDecision
            mergeable
            mergeStateStatus
            headRefOid
            repository {
              nameWithOwner
            }
            reviewRequests(first: 50) {
              nodes {
                requestedReviewer {
                  __typename
                }
              }
            }
            latestReviews(first: 50) {
              nodes {
                state
                author {
                  __typename
                  login
                }
              }
            }
            commits(last: 1) {
              nodes {
                commit {
                  statusCheckRollup {
                    state
                  }
                }
              }
            }
          }
        }
      }
      reviewed: search(query: $reviewedQuery, type: ISSUE, first: 20) {
        nodes {
          ... on PullRequest {
            id
            number
            title
            url
            additions
            deletions
            repository {
              nameWithOwner
            }
            reviews(last: 50) {
              nodes {
                submittedAt
                author {
                  login
                }
              }
            }
          }
        }
      }
      merged: search(query: $mergedQuery, type: ISSUE, first: 20) {
        nodes {
          ... on PullRequest {
            id
            number
            title
            url
            additions
            deletions
            createdAt
            mergedAt
            repository {
              nameWithOwner
            }
          }
        }
      }
    }
    """

    private static let updateBranchMutation = """
    mutation UpdateBranch($pullRequestId: ID!, $expectedHeadOid: GitObjectID) {
      updatePullRequestBranch(input: {
        pullRequestId: $pullRequestId,
        expectedHeadOid: $expectedHeadOid
      }) {
        clientMutationId
      }
    }
    """

    static func fetchPullRequests(token: String) async throws -> PullRequestLists {
        async let viewerTeamIdentities = fetchViewerTeamIdentities(token: token)

        let payload = try await performGraphQL(
            token: token,
            query: pullRequestsQuery,
            variables: [
                "awaitingReviewQuery": "is:pr is:open review-requested:@me",
                "authoredQuery": "is:pr is:open author:@me",
                // Search can't sort by review or merge time, so fetch extra and sort locally.
                "reviewedQuery": "is:pr reviewed-by:@me -author:@me sort:updated-desc",
                "mergedQuery": "is:pr is:merged author:@me sort:updated-desc",
            ],
            as: GraphQLResponse.Payload.self
        )

        let viewerIdentities = await viewerTeamIdentities.union([
            "user:\(payload.viewer.login.lowercased())"
        ])

        let viewerLogin = payload.viewer.login.lowercased()

        let awaitingReview = payload.awaitingReview.nodes.compactMap { node in
            summary(
                for: node,
                reviewRequestedAt: reviewRequestedAt(
                    for: node,
                    viewerIdentities: viewerIdentities
                ),
                status: nil
            )
        }

        let authored = payload.authored.nodes.compactMap { node in
            summary(
                for: node,
                reviewRequestedAt: nil,
                status: status(for: node, viewerLogin: viewerLogin)
            )
        }

        let awaitingReviewIDs = Set(awaitingReview.map(\.id))
        let recentlyReviewed = payload.reviewed.nodes
            .compactMap { node -> PullRequestSummary? in
                let reviewedAt = node.reviews?.nodes
                    .filter { $0.author?.login?.lowercased() == viewerLogin }
                    .compactMap(\.submittedAt)
                    .max()
                guard let reviewedAt else { return nil }
                return summary(for: node, reviewedAt: reviewedAt)
            }
            .filter { !awaitingReviewIDs.contains($0.id) }
            .sorted { ($0.reviewedAt ?? .distantPast) > ($1.reviewedAt ?? .distantPast) }
            .prefix(recentLimit)

        let recentlyMerged = payload.merged.nodes
            .compactMap { summary(for: $0) }
            .sorted { ($0.mergedAt ?? .distantPast) > ($1.mergedAt ?? .distantPast) }
            .prefix(recentLimit)

        return PullRequestLists(
            awaitingReview: awaitingReview,
            authored: authored,
            recentlyReviewed: Array(recentlyReviewed),
            recentlyMerged: Array(recentlyMerged)
        )
    }

    /// Merges the base branch into the pull request's branch, like GitHub's "Update branch" button.
    static func updateBranch(token: String, pullRequest: PullRequestSummary) async throws {
        var variables: [String: Any] = ["pullRequestId": pullRequest.id]
        if let headRefOid = pullRequest.headRefOid {
            variables["expectedHeadOid"] = headRefOid
        }

        _ = try await performGraphQL(
            token: token,
            query: updateBranchMutation,
            variables: variables,
            as: UpdateBranchPayload.self
        )
    }

    private static func performGraphQL<Payload: Decodable>(
        token: String,
        query: String,
        variables: [String: Any],
        as payloadType: Payload.Type
    ) async throws -> Payload {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("GitHubPRStatus", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": query,
            "variables": variables,
        ])

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubServiceError.invalidResponse
        }

        let result: GraphQLResult<Payload>
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            result = try decoder.decode(GraphQLResult<Payload>.self, from: data)
        } catch {
            if !(200..<300).contains(httpResponse.statusCode) {
                throw GitHubServiceError.http(httpResponse.statusCode)
            }
            throw error
        }

        if let errors = result.errors, !errors.isEmpty {
            throw GitHubServiceError.api(errors.map(\.message).joined(separator: "; "))
        }

        guard (200..<300).contains(httpResponse.statusCode),
              let payload = result.data else {
            throw GitHubServiceError.http(httpResponse.statusCode)
        }

        return payload
    }

    private static func summary(
        for node: GraphQLResponse.Node,
        reviewRequestedAt: Date? = nil,
        reviewedAt: Date? = nil,
        status: PullRequestStatus? = nil
    ) -> PullRequestSummary? {
        guard let id = node.id,
              let number = node.number,
              let title = node.title,
              let url = node.url,
              let repositoryName = node.repository?.nameWithOwner else {
            return nil
        }

        return PullRequestSummary(
            id: id,
            number: number,
            title: title.replacingOccurrences(of: "\n", with: " "),
            url: url,
            repositoryName: repositoryName,
            reviewRequestedAt: reviewRequestedAt,
            createdAt: node.createdAt,
            reviewedAt: reviewedAt,
            mergedAt: node.mergedAt,
            additions: node.additions ?? 0,
            deletions: node.deletions ?? 0,
            headRefOid: node.headRefOid,
            status: status
        )
    }

    private static func status(
        for node: GraphQLResponse.Node,
        viewerLogin: String
    ) -> PullRequestStatus {
        // Bots (such as Copilot) and the author's own thread replies don't count as reviews.
        let reviewStates = Set(
            (node.latestReviews?.nodes ?? [])
                .filter { review in
                    guard let author = review.author else { return true }
                    return author.typeName != "Bot"
                        && author.login?.lowercased() != viewerLogin
                }
                .compactMap(\.state)
        )

        let hasPendingReviewRequests = (node.reviewRequests?.nodes ?? []).contains {
            $0.requestedReviewer?.typeName != "Bot"
        }

        let review: PullRequestStatus.Review
        if node.isDraft == true {
            review = .draft
        } else if node.reviewDecision == "CHANGES_REQUESTED"
                    || (node.reviewDecision == nil && reviewStates.contains("CHANGES_REQUESTED")) {
            review = .changesRequested
        } else if node.reviewDecision == "APPROVED"
                    || (node.reviewDecision == nil && reviewStates.contains("APPROVED")) {
            review = .approved
        } else if hasPendingReviewRequests {
            // Someone still owes a review, even if others have already reviewed.
            review = .awaitingReview
        } else if !reviewStates.isDisjoint(with: ["COMMENTED", "APPROVED", "CHANGES_REQUESTED"]) {
            review = .reviewed
        } else {
            review = .noReviewers
        }

        let checksState = node.commits?.nodes.first?.commit.statusCheckRollup?.state

        return PullRequestStatus(
            review: review,
            hasConflicts: node.mergeable == "CONFLICTING" || node.mergeStateStatus == "DIRTY",
            isOutOfDate: node.mergeStateStatus == "BEHIND",
            hasFailingChecks: checksState == "FAILURE" || checksState == "ERROR",
            isMergeabilityPending: node.mergeable == "UNKNOWN"
        )
    }

    private static func reviewRequestedAt(
        for node: GraphQLResponse.Node,
        viewerIdentities: Set<String>
    ) -> Date? {
        let currentReviewerIdentities = Set(
            (node.reviewRequests?.nodes ?? [])
                .compactMap { $0.requestedReviewer?.identityKey }
        )
        let matchingIdentities = currentReviewerIdentities.intersection(viewerIdentities)
        let relevantIdentities = matchingIdentities.isEmpty
            ? currentReviewerIdentities
            : matchingIdentities

        let events = node.timelineItems?.nodes ?? []
        let matchingDates = events.compactMap { event -> Date? in
            guard let identity = event.requestedReviewer?.identityKey,
                  relevantIdentities.contains(identity) else {
                return nil
            }
            return event.createdAt
        }

        return matchingDates.max() ?? events.compactMap(\.createdAt).max()
    }

    private static func fetchViewerTeamIdentities(token: String) async -> Set<String> {
        var components = URLComponents(string: "https://api.github.com/user/teams")!
        components.queryItems = [
            URLQueryItem(name: "per_page", value: "100")
        ]

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("GitHubPRStatus", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                return []
            }

            let memberships = try JSONDecoder().decode([TeamMembership].self, from: data)
            return Set(
                memberships.map {
                    "team:\($0.organization.login.lowercased())/\($0.slug.lowercased())"
                }
            )
        } catch {
            return []
        }
    }
}

private struct GraphQLResult<Payload: Decodable>: Decodable {
    let data: Payload?
    let errors: [GraphQLError]?
}

private struct UpdateBranchPayload: Decodable {}

private enum GraphQLResponse {
    struct Payload: Decodable {
        let viewer: Viewer
        let awaitingReview: Search
        let authored: Search
        let reviewed: Search
        let merged: Search
    }

    struct Viewer: Decodable {
        let login: String
    }

    struct Search: Decodable {
        let nodes: [Node]
    }

    struct Node: Decodable {
        let id: String?
        let number: Int?
        let title: String?
        let url: URL?
        let additions: Int?
        let deletions: Int?
        let createdAt: Date?
        let mergedAt: Date?
        let isDraft: Bool?
        let reviewDecision: String?
        let mergeable: String?
        let mergeStateStatus: String?
        let headRefOid: String?
        let repository: Repository?
        let reviewRequests: ReviewRequests?
        let timelineItems: TimelineItems?
        let latestReviews: Reviews?
        let reviews: Reviews?
        let commits: Commits?
    }

    struct Repository: Decodable {
        let nameWithOwner: String
    }

    struct ReviewRequests: Decodable {
        let nodes: [ReviewRequest]?
    }

    struct ReviewRequest: Decodable {
        let requestedReviewer: Reviewer?
    }

    struct TimelineItems: Decodable {
        let nodes: [TimelineItem]
    }

    struct TimelineItem: Decodable {
        let createdAt: Date?
        let requestedReviewer: Reviewer?
    }

    struct Reviews: Decodable {
        let nodes: [Review]
    }

    struct Review: Decodable {
        let state: String?
        let submittedAt: Date?
        let author: Author?
    }

    struct Author: Decodable {
        let typeName: String?
        let login: String?

        enum CodingKeys: String, CodingKey {
            case typeName = "__typename"
            case login
        }
    }

    struct Commits: Decodable {
        let nodes: [CommitNode]
    }

    struct CommitNode: Decodable {
        let commit: Commit
    }

    struct Commit: Decodable {
        let statusCheckRollup: StatusCheckRollup?
    }

    struct StatusCheckRollup: Decodable {
        let state: String
    }

    struct Reviewer: Decodable {
        let typeName: String?
        let login: String?
        let slug: String?
        let organization: Organization?

        enum CodingKeys: String, CodingKey {
            case typeName = "__typename"
            case login
            case slug
            case organization
        }

        var identityKey: String? {
            if let login {
                return "user:\(login.lowercased())"
            }
            if let slug, let organization {
                return "team:\(organization.login.lowercased())/\(slug.lowercased())"
            }
            return nil
        }
    }

    struct Organization: Decodable {
        let login: String
    }
}

private struct GraphQLError: Decodable {
    let message: String
}

private struct TeamMembership: Decodable {
    let slug: String
    let organization: Organization

    struct Organization: Decodable {
        let login: String
    }
}
