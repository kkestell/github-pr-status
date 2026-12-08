import AppKit
import SwiftUI

@main
struct PRStatusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var iconHost: PassthroughHostingView<MenuBarIcon>?
    private var popover: NSPopover?
    private var monitor: ReviewMonitor?
    private let popoverState = ReviewPopoverState()
    private(set) var isBadgeVisible = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let monitor = ReviewMonitor()
        monitor.onPullRequestsChanged = { [weak self] count in
            self?.updateBadge(count: count)
        }
        self.monitor = monitor

        let statusItem = NSStatusBar.system.statusItem(withLength: 24)
        self.statusItem = statusItem

        let iconHost = PassthroughHostingView(
            rootView: MenuBarIcon(showsBadge: isBadgeVisible)
        )
        iconHost.translatesAutoresizingMaskIntoConstraints = false
        self.iconHost = iconHost

        guard let button = statusItem.button else { return }
        button.addSubview(iconHost)
        NSLayoutConstraint.activate([
            iconHost.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            iconHost.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            iconHost.widthAnchor.constraint(equalToConstant: 20),
            iconHost.heightAnchor.constraint(equalToConstant: 20),
        ])
        button.target = self
        button.action = #selector(togglePopover)

        configurePopover(with: monitor)
        updateBadge(count: 0)
        monitor.startPolling()
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.stopPolling()
    }

    private func updateBadge(count: Int) {
        let isVisible = count > 0
        isBadgeVisible = isVisible
        iconHost?.rootView = MenuBarIcon(showsBadge: isVisible)
        if let monitor {
            popover?.contentSize = ReviewPopoverView.preferredSize(for: monitor)
        }

        let label: String
        if isVisible {
            label = count == 1
                ? "GitHub PR Status, 1 pull request awaiting review"
                : "GitHub PR Status, \(count) pull requests awaiting review"
        } else {
            label = "GitHub PR Status"
        }

        statusItem?.button?.setAccessibilityLabel(label)
        statusItem?.button?.toolTip = label
    }

    private func configurePopover(with monitor: ReviewMonitor) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = ReviewPopoverView.preferredSize(for: monitor)
        popover.contentViewController = NSHostingController(
            rootView: ReviewPopoverView(
                monitor: monitor,
                state: popoverState,
                onChat: { [weak self] pullRequest in
                    self?.openInClaude(pullRequest, prompt: pullRequest.url.absoluteString)
                },
                onOpen: { [weak self] pullRequest in
                    self?.popover?.performClose(nil)
                    NSWorkspace.shared.open(pullRequest.url)
                },
                onIgnore: { [weak monitor] pullRequest in
                    monitor?.ignore(pullRequest)
                },
                onUpdateBranch: { [weak self, weak monitor] pullRequest in
                    Task {
                        do {
                            try await monitor?.updateBranch(pullRequest)
                        } catch {
                            self?.showUpdateBranchError(error, for: pullRequest)
                        }
                    }
                },
                onOpenGitHub: {
                    NSWorkspace.shared.open(URL(string: "https://github.com")!)
                },
                onQuit: {
                    NSApp.terminate(nil)
                }
            )
        )
        self.popover = popover
    }

    @objc private func togglePopover() {
        guard let popover, let button = statusItem?.button else { return }

        if popover.isShown {
            popover.performClose(nil)
            return
        }

        if let monitor {
            popoverState.selectInitialGroup(for: monitor)
        }

        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        monitor?.refreshNow()
    }

    private func openInClaude(_ pullRequest: PullRequestSummary, prompt: String) {
        openClaude(with: [
            URLQueryItem(name: "repo", value: pullRequest.repositoryName),
            URLQueryItem(name: "q", value: prompt),
        ])
    }

    /// Opens a Claude Code deep link. Its handler starts the session in a terminal outside
    /// this app's process tree, so quitting or relaunching the app leaves the session running.
    private func openClaude(with queryItems: [URLQueryItem]) {
        popover?.performClose(nil)

        var components = URLComponents()
        components.scheme = "claude-cli"
        components.host = "open"
        components.queryItems = queryItems
        guard let deepLink = components.url else {
            return
        }

        NSWorkspace.shared.open(deepLink, configuration: .init()) { [weak self] _, error in
            guard let error else { return }

            Task { @MainActor in
                self?.showClaudeLinkError(error)
            }
        }
    }

    private func showUpdateBranchError(_ error: Error, for pullRequest: PullRequestSummary) {
        let alert = NSAlert()
        alert.messageText = "Could not update \(pullRequest.repositoryShortName) #\(pullRequest.number)"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")

        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func showClaudeLinkError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Could not open Claude Code"
        alert.informativeText = """
        Install Claude Code and start it once in your terminal to register the claude-cli:// URL scheme.

        \(error.localizedDescription)
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")

        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

private struct MenuBarIcon: View {
    let showsBadge: Bool

    private static let mark: NSImage = {
        let source = NSImage(named: "GitHubMark")!
        let image = NSImage(size: NSSize(width: 15, height: 15), flipped: false) { rect in
            source.draw(in: rect)
            return true
        }
        image.isTemplate = true
        return image
    }()

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: Self.mark)
                .renderingMode(.template)
                .padding(2.5)

            if showsBadge {
                Circle()
                    .fill(.red)
                    .frame(width: 6.5, height: 6.5)
                    .overlay {
                        Circle()
                            .stroke(.white, lineWidth: 1)
                    }
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityLabel(showsBadge ? "GitHub PR Status, notification" : "GitHub PR Status")
    }
}

private final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

