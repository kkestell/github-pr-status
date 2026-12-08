# GitHub PR Status

A SwiftUI macOS menu bar app that shows the GitHub logo, with a badge when pull
requests are awaiting your review.

The app checks GitHub every 15 minutes and each time you open the popover. The
popover has two tabs.

**Awaiting Your Review** lists each PR's waiting time, repository, number,
title, lines added, and lines removed in aligned columns. Additions are green
and deletions are red. The waiting time is based on when your review was
requested and updates each minute. Below them, your five most recently reviewed
PRs are listed dimmed, with how long ago you reviewed each.

**Your Pull Requests** lists your own open pull requests, with how long each has
been open and its status:

- **Review:** Draft, No reviewers, Awaiting review, Reviewed (comments but no
  approval), Changes requested, or Approved. Awaiting review takes precedence
  over Reviewed while any requested reviewer hasn't reviewed yet. Bot reviews
  and review requests are ignored.
- **Conflicts:** the branch has merge conflicts.
- **Out of date:** the branch is behind its base branch.
- **Checks failing:** the latest commit's checks failed.

PRs that need something from you are listed first, then approved PRs, then PRs
waiting on reviewers, then drafts. Your five most recently merged PRs follow,
dimmed, with how long ago each was merged.

The popover opens on **Awaiting Your Review**, unless that tab is empty and one
of your PRs has changes requested, conflicts, is out of date, or has failing
checks. Then it opens on **Your Pull Requests**. The menu bar badge only
reflects PRs awaiting your review.

Clicking any row opens the PR on GitHub. Right-click a row for more actions:

- **Copy Link:** copies the PR URL.
- **Chat:** opens a Claude Code session with the PR URL as the prompt. The
  session starts in your local clone when Claude Code recognizes the
  repository, and the prompt is not sent until you press Enter.
- **Update Branch** (your PRs that are out of date without conflicts): merges
  the base branch into the PR branch, like GitHub's "Update branch" button.
- **Ignore** (open PRs only): hides the PR until the app quits.

Chat uses Claude Code's `claude-cli://` URL scheme, which Claude Code registers
the first time you run it in a terminal.

## Requirements

- macOS 13 or later
- Xcode 15 or later, to build from source
- The GitHub CLI (`gh`), authenticated with access to your repositories
- Claude Code, for Chat

## Authentication

The app reads a token from `GITHUB_TOKEN` or `GH_TOKEN` first. If neither is
set, it runs:

```sh
gh auth token --hostname github.com
```

To authenticate the GitHub CLI, run `gh auth login`. With multiple `gh`
accounts, the app uses the active account; switch it with `gh auth switch`.

## Install

Download `PRStatus.zip` from the latest
[release](https://github.com/kkestell/github-pr-status/releases/latest), unzip
it, and move `PRStatus.app` to `/Applications`. The app is not notarized, so
clear the quarantine flag before opening it:

```sh
xattr -dr com.apple.quarantine /Applications/PRStatus.app
```

To publish a release, push a tag such as `v1.0.0`. The Release workflow builds
the app and attaches it to a GitHub release for that tag.

## Build from source

1. Open `PRStatus.xcodeproj` in Xcode.
2. Select the **PRStatus** scheme and **My Mac**.
3. Press **Run** (`⌘R`).

The app has no Dock icon or main window. Click the GitHub logo in the menu bar
to open the popover, refresh the list, open GitHub, or quit the app.
