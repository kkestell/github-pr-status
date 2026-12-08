import AppKit
import SwiftUI

enum PullRequestGroup: Hashable {
    case awaitingReview
    case authored

    var title: String {
        switch self {
        case .awaitingReview:
            return "Awaiting Your Review"
        case .authored:
            return "Your Pull Requests"
        }
    }

    var timeColumnTitle: String {
        switch self {
        case .awaitingReview:
            return "WAITING"
        case .authored:
            return "OPEN"
        }
    }

    var emptyMessage: String {
        switch self {
        case .awaitingReview:
            return "No pull requests awaiting review"
        case .authored:
            return "No open pull requests"
        }
    }

    fileprivate var activeKind: PullRequestRowKind {
        switch self {
        case .awaitingReview:
            return .awaitingReview
        case .authored:
            return .authored
        }
    }

    fileprivate var historyKind: PullRequestRowKind {
        switch self {
        case .awaitingReview:
            return .reviewed
        case .authored:
            return .merged
        }
    }
}

/// The popover's selected tab, owned outside the view so it can be chosen each time the popover opens.
@MainActor
final class ReviewPopoverState: ObservableObject {
    @Published var selectedGroup: PullRequestGroup = .awaitingReview

    /// Opens on Your Pull Requests when nothing awaits your review but one of your PRs needs action.
    func selectInitialGroup(for monitor: ReviewMonitor) {
        let authoredNeedsAction = monitor.authored.contains { $0.status?.needsAction == true }
        selectedGroup = monitor.awaitingReview.isEmpty && authoredNeedsAction
            ? .authored
            : .awaitingReview
    }
}

private enum PullRequestRowKind {
    case awaitingReview
    case reviewed
    case authored
    case merged

    /// Recently reviewed or merged pull requests are shown dimmed for reference.
    var isHistory: Bool {
        self == .reviewed || self == .merged
    }

    var showsStatus: Bool {
        self == .authored || self == .merged
    }
}

struct ReviewPopoverView: View {
    static let minimumSize = NSSize(width: 740, height: 260)
    static let maximumSize = NSSize(width: 1200, height: 640)

    static func preferredSize(for monitor: ReviewMonitor) -> NSSize {
        preferredSize(for: monitor, columnWidths: columnWidths(for: monitor))
    }

    private static func columnWidths(for monitor: ReviewMonitor) -> ReviewColumnWidths {
        ReviewColumnWidths.make(
            for: monitor.awaitingReview + monitor.recentlyReviewed
                + monitor.authored + monitor.recentlyMerged,
            updatingBranchIDs: monitor.updatingBranchIDs
        )
    }

    private static func preferredSize(
        for monitor: ReviewMonitor,
        columnWidths: ReviewColumnWidths
    ) -> NSSize {
        // Sized for the taller tab so switching tabs doesn't resize the popover.
        let contentHeight = max(
            sectionHeight(
                activeCount: monitor.awaitingReview.count,
                historyCount: monitor.recentlyReviewed.count
            ),
            sectionHeight(
                activeCount: monitor.authored.count,
                historyCount: monitor.recentlyMerged.count
            )
        )
        let dividersHeight: CGFloat = 2

        let bodyFont = NSFont.systemFont(ofSize: 12)
        let maximumReviewTitleWidth = (monitor.awaitingReview + monitor.recentlyReviewed).map {
            ReviewColumnWidths.textWidth($0.title, font: bodyFont)
        }.max() ?? 0
        let maximumAuthoredTitleWidth = (monitor.authored + monitor.recentlyMerged).map {
            ReviewColumnWidths.textWidth($0.title, font: bodyFont)
                + Layout.spacing
                + columnWidths.status
        }.max() ?? 0
        let fixedColumnsWidth = columnWidths.waiting
            + columnWidths.repository
            + columnWidths.number
            + columnWidths.additions
            + columnWidths.deletions
        let horizontalChrome = Layout.horizontalPadding * 2 + Layout.spacing * 5
        let idealWidth = fixedColumnsWidth
            + max(maximumReviewTitleWidth, maximumAuthoredTitleWidth)
            + horizontalChrome
            + 12
        let idealHeight = Layout.headerHeight + Layout.footerHeight + dividersHeight + contentHeight

        return NSSize(
            width: min(max(idealWidth, minimumSize.width), maximumSize.width),
            height: min(max(idealHeight, minimumSize.height), maximumSize.height)
        )
    }

    private static func sectionHeight(activeCount: Int, historyCount: Int) -> CGFloat {
        let visibleRows = max(activeCount, 1) + historyCount
        let rowsHeight = CGFloat(visibleRows) * Layout.rowHeight
        let separatorsHeight = CGFloat(visibleRows - 1)
        return Layout.tableHeaderHeight + 1 + rowsHeight + separatorsHeight
    }

    @ObservedObject var monitor: ReviewMonitor
    @ObservedObject var state: ReviewPopoverState
    let onChat: (PullRequestSummary) -> Void
    let onOpen: (PullRequestSummary) -> Void
    let onIgnore: (PullRequestSummary) -> Void
    let onUpdateBranch: (PullRequestSummary) -> Void
    let onOpenGitHub: () -> Void
    let onQuit: () -> Void

    private enum Layout {
        static let horizontalPadding: CGFloat = 12
        static let spacing: CGFloat = 6
        static let headerHeight: CGFloat = 44
        static let tableHeaderHeight: CGFloat = 24
        static let rowHeight: CGFloat = 36
        static let footerHeight: CGFloat = 38
    }

    var body: some View {
        let columnWidths = Self.columnWidths(for: monitor)
        let size = Self.preferredSize(for: monitor, columnWidths: columnWidths)

        VStack(spacing: 0) {
            header
            Divider()
            content(widths: columnWidths)
            Divider()
            footer
        }
        .frame(
            width: size.width,
            height: size.height
        )
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image("GitHubMark")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 15)

            GroupTabs(
                selection: $state.selectedGroup,
                awaitingReviewCount: monitor.awaitingReview.count,
                authoredCount: monitor.authored.count
            )

            Spacer()

            if monitor.isRefreshing {
                ProgressView()
                    .controlSize(.small)
            }

            Button {
                monitor.refreshNow()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(monitor.isRefreshing)
            .help("Refresh now")
        }
        .padding(.horizontal, Layout.horizontalPadding)
        .frame(height: Layout.headerHeight)
    }

    private func sectionHeader(
        _ group: PullRequestGroup,
        widths: ReviewColumnWidths
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: Layout.spacing) {
                columnHeader(group.timeColumnTitle, width: widths.waiting, alignment: .leading)
                columnHeader("REPOSITORY", width: widths.repository, alignment: .leading)
                columnHeader("PR", width: widths.number, alignment: .trailing)
                columnHeader("TITLE", width: nil, alignment: .leading)
                if group == .authored {
                    columnHeader("STATUS", width: widths.status, alignment: .leading)
                }
                Color.clear.frame(width: widths.additions)
                Color.clear.frame(width: widths.deletions)
            }
            .padding(.horizontal, Layout.horizontalPadding)
            .frame(height: Layout.tableHeaderHeight)
            .background(Color.primary.opacity(0.05))

            Divider()
        }
        .background(.bar)
    }

    @ViewBuilder
    private func columnHeader(
        _ title: String,
        width: CGFloat?,
        alignment: Alignment
    ) -> some View {
        if let width {
            columnHeaderText(title)
                .frame(width: width, alignment: alignment)
        } else {
            columnHeaderText(title)
                .frame(maxWidth: .infinity, alignment: alignment)
        }
    }

    private func columnHeaderText(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    @ViewBuilder
    private func content(widths: ReviewColumnWidths) -> some View {
        if let errorMessage = monitor.errorMessage {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)

                Text("Couldn’t check GitHub")
                    .font(.system(size: 13, weight: .semibold))

                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 540)

                Button("Try Again") {
                    monitor.refreshNow()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(monitor.isRefreshing)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)
        } else if monitor.awaitingReview.isEmpty && monitor.authored.isEmpty
                    && monitor.recentlyReviewed.isEmpty && monitor.recentlyMerged.isEmpty
                    && monitor.isRefreshing {
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking GitHub…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TimelineView(.periodic(from: .now, by: 60)) { timeline in
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        switch state.selectedGroup {
                        case .awaitingReview:
                            section(
                                .awaitingReview,
                                pullRequests: monitor.awaitingReview,
                                history: monitor.recentlyReviewed,
                                now: timeline.date,
                                widths: widths
                            )
                        case .authored:
                            section(
                                .authored,
                                pullRequests: monitor.authored,
                                history: monitor.recentlyMerged,
                                now: timeline.date,
                                widths: widths
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func section(
        _ group: PullRequestGroup,
        pullRequests: [PullRequestSummary],
        history: [PullRequestSummary],
        now: Date,
        widths: ReviewColumnWidths
    ) -> some View {
        let rows = pullRequests.map { (pullRequest: $0, kind: group.activeKind) }
            + history.map { (pullRequest: $0, kind: group.historyKind) }

        return Section {
            if pullRequests.isEmpty {
                Text(group.emptyMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: Layout.rowHeight)
            }

            ForEach(Array(rows.enumerated()), id: \.element.pullRequest.id) { index, row in
                let pullRequest = row.pullRequest

                if index > 0 || pullRequests.isEmpty {
                    Divider()
                        .padding(.leading, Layout.horizontalPadding)
                }

                PullRequestRow(
                    pullRequest: pullRequest,
                    kind: row.kind,
                    now: now,
                    widths: widths,
                    isUpdatingBranch: monitor.updatingBranchIDs.contains(pullRequest.id),
                    onOpen: {
                        onOpen(pullRequest)
                    },
                    onChat: {
                        onChat(pullRequest)
                    },
                    onIgnore: {
                        withAnimation(.easeOut(duration: 0.12)) {
                            onIgnore(pullRequest)
                        }
                    },
                    onUpdateBranch: {
                        onUpdateBranch(pullRequest)
                    }
                )
            }
        } header: {
            sectionHeader(group, widths: widths)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("Open GitHub", action: onOpenGitHub)
                .buttonStyle(.link)
                .font(.system(size: 11))

            Spacer()

            Button("Quit", action: onQuit)
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .keyboardShortcut("q")
        }
        .padding(.horizontal, Layout.horizontalPadding)
        .frame(height: Layout.footerHeight)
    }
}

/// A segmented-style tab control; NSSegmentedControl can't show a count badge.
private struct GroupTabs: View {
    @Binding var selection: PullRequestGroup
    let awaitingReviewCount: Int
    let authoredCount: Int

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 2) {
            tab(.awaitingReview, count: awaitingReviewCount)
            tab(.authored, count: authoredCount)
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.primary.opacity(0.08))
        )
    }

    private func tab(_ group: PullRequestGroup, count: Int) -> some View {
        let isSelected = selection == group

        return Button {
            selection = group
        } label: {
            HStack(spacing: 5) {
                Text(group.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)

                if count > 0 {
                    CountBadge(count: count)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 22)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(colorScheme == .dark ? Color.white.opacity(0.18) : Color.white)
                        .shadow(color: .black.opacity(0.15), radius: 0.5, y: 0.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count > 0 ? "\(group.title), \(count)" : group.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct CountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(
                Capsule()
                    .fill(Color(nsColor: .systemRed))
            )
    }
}

private struct ReviewColumnWidths {
    let waiting: CGFloat
    let repository: CGFloat
    let number: CGFloat
    let status: CGFloat
    let additions: CGFloat
    let deletions: CGFloat

    static func make(
        for pullRequests: [PullRequestSummary],
        updatingBranchIDs: Set<String>
    ) -> Self {
        let bodyFont = NSFont.systemFont(ofSize: 12)
        let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let headerFont = NSFont.systemFont(ofSize: 10, weight: .semibold)

        let waitingWidth = max(
            textWidth("WAITING", font: headerFont),
            textWidth("23h 59m", font: numberFont)
        )
        let repositoryWidth = min(
            max(
                textWidth("REPOSITORY", font: headerFont),
                pullRequests.map {
                    textWidth($0.repositoryShortName, font: bodyFont)
                }.max() ?? 0
            ),
            220
        )
        let numberWidth = max(
            textWidth("PR", font: headerFont),
            pullRequests.map {
                textWidth("#\($0.number)", font: numberFont)
            }.max() ?? 0
        )
        let statusWidth = max(
            textWidth("STATUS", font: headerFont),
            pullRequests
                .map { $0.badges(isUpdatingBranch: updatingBranchIDs.contains($0.id)) }
                .filter { !$0.isEmpty }
                .map(StatusBadges.width(for:))
                .max() ?? 0
        )
        let additionsWidth = pullRequests.map {
            textWidth("+\($0.additions.formatted())", font: numberFont)
        }.max() ?? 0
        let deletionsWidth = pullRequests.map {
            textWidth("-\($0.deletions.formatted())", font: numberFont)
        }.max() ?? 0

        return Self(
            waiting: ceil(waitingWidth) + 4,
            repository: ceil(repositoryWidth) + 6,
            number: ceil(numberWidth) + 4,
            status: ceil(statusWidth) + 4,
            additions: ceil(additionsWidth) + 4,
            deletions: ceil(deletionsWidth) + 4
        )
    }

    static func textWidth(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }
}

private struct StatusBadge: Hashable {
    enum Tone {
        case neutral
        case info
        case success
        case warning
        case critical
        case merged

        var color: Color {
            switch self {
            case .neutral:
                return .secondary
            case .info:
                return Color(nsColor: .systemBlue)
            case .success:
                return Color(nsColor: .systemGreen)
            case .warning:
                return Color(nsColor: .systemOrange)
            case .critical:
                return Color(nsColor: .systemRed)
            case .merged:
                return Color(nsColor: .systemPurple)
            }
        }
    }

    let label: String
    let tone: Tone
    var isBusy = false
}

private extension PullRequestStatus {
    func badges(isUpdatingBranch: Bool) -> [StatusBadge] {
        var badges: [StatusBadge]

        switch review {
        case .draft:
            badges = [StatusBadge(label: "Draft", tone: .neutral)]
        case .noReviewers:
            badges = [StatusBadge(label: "No reviewers", tone: .warning)]
        case .awaitingReview:
            badges = [StatusBadge(label: "Awaiting review", tone: .neutral)]
        case .reviewed:
            badges = [StatusBadge(label: "Reviewed", tone: .info)]
        case .changesRequested:
            badges = [StatusBadge(label: "Changes requested", tone: .critical)]
        case .approved:
            badges = [StatusBadge(label: "Approved", tone: .success)]
        }

        if hasConflicts {
            badges.append(StatusBadge(label: "Conflicts", tone: .critical))
        }
        if isOutOfDate {
            badges.append(StatusBadge(label: "Out of date", tone: .warning, isBusy: isUpdatingBranch))
        }
        if hasFailingChecks {
            badges.append(StatusBadge(label: "Checks failing", tone: .critical))
        }

        return badges
    }
}

private extension PullRequestSummary {
    /// GitHub only offers "Update branch" when the branch is behind and merges cleanly.
    var canUpdateBranch: Bool {
        guard let status else { return false }
        return status.isOutOfDate && !status.hasConflicts
    }

    func badges(isUpdatingBranch: Bool) -> [StatusBadge] {
        if let status {
            return status.badges(isUpdatingBranch: isUpdatingBranch)
        }
        if mergedAt != nil {
            return [StatusBadge(label: "Merged", tone: .merged)]
        }
        return []
    }
}

private struct StatusBadges: View {
    private static let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private static let horizontalPadding: CGFloat = 6
    private static let spacing: CGFloat = 4
    private static let spinnerSize: CGFloat = 9
    private static let spinnerSpacing: CGFloat = 4

    static func width(for badges: [StatusBadge]) -> CGFloat {
        let badgesWidth = badges.map {
            ceil(ReviewColumnWidths.textWidth($0.label, font: font))
                + horizontalPadding * 2
                + ($0.isBusy ? spinnerSize + spinnerSpacing : 0)
        }.reduce(0, +)
        return badgesWidth + spacing * CGFloat(max(badges.count - 1, 0))
    }

    let badges: [StatusBadge]

    var body: some View {
        HStack(spacing: Self.spacing) {
            ForEach(badges, id: \.self) { badge in
                HStack(spacing: Self.spinnerSpacing) {
                    if badge.isBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.6)
                            .frame(width: Self.spinnerSize, height: Self.spinnerSize)
                    }

                    Text(badge.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(badge.tone.color)
                        .lineLimit(1)
                        .fixedSize()
                }
                .padding(.horizontal, Self.horizontalPadding)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(badge.tone.color.opacity(0.14))
                    )
            }
        }
    }
}

private struct PullRequestRow: View {
    let pullRequest: PullRequestSummary
    let kind: PullRequestRowKind
    let now: Date
    let widths: ReviewColumnWidths
    let isUpdatingBranch: Bool
    let onOpen: () -> Void
    let onChat: () -> Void
    let onIgnore: () -> Void
    let onUpdateBranch: () -> Void

    @State private var isHovering = false

    private enum Layout {
        static let horizontalPadding: CGFloat = 12
        static let spacing: CGFloat = 6
        static let rowHeight: CGFloat = 36
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: Layout.spacing) {
                Text(elapsedDescription)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: widths.waiting, alignment: .leading)
                    .help(elapsedHelp)

                Text(pullRequest.repositoryShortName)
                    .frame(width: widths.repository, alignment: .leading)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(pullRequest.repositoryShortName)

                Text(verbatim: "#\(pullRequest.number)")
                    .monospacedDigit()
                    .frame(width: widths.number, alignment: .trailing)

                Text(pullRequest.title)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(pullRequest.title)

                if kind.showsStatus {
                    StatusBadges(badges: pullRequest.badges(isUpdatingBranch: isUpdatingBranch))
                        .frame(width: widths.status, alignment: .leading)
                }

                Text(verbatim: "+\(pullRequest.additions.formatted())")
                    .foregroundStyle(Color(nsColor: .systemGreen))
                    .monospacedDigit()
                    .frame(width: widths.additions, alignment: .trailing)
                    .help("\(pullRequest.additions) lines added")

                Text(verbatim: "-\(pullRequest.deletions.formatted())")
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .monospacedDigit()
                    .frame(width: widths.deletions, alignment: .trailing)
                    .help("\(pullRequest.deletions) lines removed")
            }
            .font(.system(size: 12))
            .padding(.horizontal, Layout.horizontalPadding)
            .frame(maxWidth: .infinity)
            .frame(height: Layout.rowHeight)
            .opacity(kind.isHistory ? 0.45 : 1)
            .background(isHovering ? Color.accentColor.opacity(0.08) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(rowHelp)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint)
        .contextMenu {
            Button("Copy Link", action: copyLink)
            Divider()
            Button("Chat", action: onChat)
            if kind == .authored && pullRequest.canUpdateBranch {
                Button("Update Branch", action: onUpdateBranch)
                    .disabled(isUpdatingBranch)
            }
            if !kind.isHistory {
                Divider()
                Button("Ignore", role: .destructive, action: onIgnore)
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                isHovering = hovering
            }
        }
    }

    private func copyLink() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pullRequest.url.absoluteString, forType: .string)
    }

    private var elapsedSince: Date? {
        switch kind {
        case .awaitingReview:
            return pullRequest.reviewRequestedAt
        case .reviewed:
            return pullRequest.reviewedAt
        case .authored:
            return pullRequest.createdAt
        case .merged:
            return pullRequest.mergedAt
        }
    }

    private var elapsedEvent: String {
        switch kind {
        case .awaitingReview:
            return "Review requested"
        case .reviewed:
            return "Reviewed"
        case .authored:
            return "Opened"
        case .merged:
            return "Merged"
        }
    }

    private var elapsedDescription: String {
        guard let elapsedSince else {
            return "—"
        }

        let seconds = max(0, Int(now.timeIntervalSince(elapsedSince)))
        if seconds < 60 {
            return "now"
        }

        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes)m"
        }

        let hours = minutes / 60
        if hours < 24 {
            let remainingMinutes = minutes % 60
            return remainingMinutes == 0
                ? "\(hours)h"
                : "\(hours)h \(remainingMinutes)m"
        }

        let days = hours / 24
        if days < 30 {
            return "\(days)d"
        }

        if days < 365 {
            return "\(days / 30)mo"
        }

        return "\(days / 365)y"
    }

    private var elapsedHelp: String {
        guard let elapsedSince else {
            return "\(elapsedEvent) time unavailable"
        }
        return "\(elapsedEvent) \(elapsedSince.formatted(date: .abbreviated, time: .shortened))"
    }

    private var rowHelp: String {
        "Open \(pullRequest.repositoryName) #\(pullRequest.number) on GitHub"
    }

    private var accessibilityLabel: String {
        let timeLabel: String
        switch kind {
        case .awaitingReview:
            timeLabel = "Waiting"
        case .authored:
            timeLabel = "Open"
        case .reviewed, .merged:
            timeLabel = elapsedEvent
        }
        let statusLabel = pullRequest.status.map {
            ", " + $0.badges(isUpdatingBranch: isUpdatingBranch).map(\.label).joined(separator: ", ")
        } ?? ""

        return "\(timeLabel) \(elapsedDescription), \(pullRequest.repositoryShortName) "
            + "#\(pullRequest.number), +\(pullRequest.additions) "
            + "-\(pullRequest.deletions)\(statusLabel): \(pullRequest.title)"
    }

    private var accessibilityHint: String {
        "Opens the pull request on GitHub"
    }
}
