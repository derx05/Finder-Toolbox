import AppKit

// Shows a modal alert only when a batch has failures — clean runs are silent.
enum SummaryDialog {
    /// Above this many lines the alert switches from inline `informativeText`
    /// to a scrollable text view, so a long failure list doesn't stretch the
    /// window off-screen.
    private static let scrollableThreshold = 6
    private static let scrollableWidth: CGFloat = 540
    private static let scrollableHeight: CGFloat = 260

    /// What the batch was doing, for the alert's wording.
    enum Action {
        case rename, move, copy, undo

        var verb: String {
            switch self {
            case .rename: "rename"
            case .move:   "move"
            case .copy:   "copy"
            case .undo:   "restore"
            }
        }

        var pastParticiple: String {
            switch self {
            case .rename: "renamed"
            case .move:   "moved"
            case .copy:   "copied"
            case .undo:   "restored"
            }
        }
    }

    static func showIfNeeded(_ summary: BatchSummary, action: Action = .rename) {
        guard summary.hasIssues else { return }
        let content = message(for: summary, action: action)

        let alert = NSAlert()
        alert.messageText = content.title
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")

        if content.details.count <= scrollableThreshold {
            alert.informativeText = ([content.lead] + content.details)
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        } else {
            alert.informativeText = content.lead
            alert.accessoryView = makeScrollableTextView(content: content.details.joined(separator: "\n\n"))
        }

        _ = runModalActivated(alert)
    }

    /// Builds the alert text. A single failure gets the item in the title
    /// and the reason as the body; several failures get a count in the
    /// title and one short paragraph per item.
    static func message(for summary: BatchSummary, action: Action) -> (title: String, lead: String, details: [String]) {
        let failed = summary.failed
        let done = summary.renamedCount

        if failed.count == 1, let only = failed.first {
            let (url, reason) = only
            let title = "Couldn’t \(action.verb) “\(url.lastPathComponent)”"
            let lead = done > 0
                ? "\(sentence(reason)) The other \(itemCount(done)) \(done == 1 ? "was" : "were") \(action.pastParticiple)."
                : sentence(reason)
            return (title, lead, [])
        }

        let total = failed.count + done
        let title = done > 0
            ? "Couldn’t \(action.verb) \(failed.count) of \(total) items"
            : "Couldn’t \(action.verb) \(itemCount(failed.count))"
        let lead = done > 0
            ? "\(itemCount(done).capitalizedFirst) \(done == 1 ? "was" : "were") \(action.pastParticiple). These weren’t:"
            : "Nothing was \(action.pastParticiple):"
        let details = failed.map { url, reason in
            "\(url.lastPathComponent)\n\(sentence(reason))"
        }
        return (title, lead, details)
    }

    private static func itemCount(_ n: Int) -> String {
        n == 1 ? "1 item" : "\(n) items"
    }

    /// Ensures a reason reads as a sentence: capitalized, ending in a period.
    private static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return trimmed }
        let ended = ".!?".contains(last) ? trimmed : trimmed + "."
        return ended.capitalizedFirst
    }

    /// Shown before any work starts when a dropped folder contains the
    /// drop target. Nothing has been touched at this point.
    static func showFolderIntoItself(folder: URL, target: URL) {
        let alert = NSAlert()
        alert.messageText = "Can’t move “\(folder.lastPathComponent)” into itself"
        alert.informativeText = """
            You dropped it on “\(target.lastPathComponent)”, which is inside it. Nothing was changed.

            In column view, the drop target is the folder selected in the last column.
            """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        _ = runModalActivated(alert)
    }

    /// Shown when a drop-targets move was denied by TCC on the destination
    /// path. Distinct from `showPermissionDenied()` (Automation): the user
    /// has already granted Automation; what's missing is Full Disk Access
    /// (or a per-folder Files & Folders grant) for the AppleScript caller.
    static func showFullDiskAccessRequired() {
        let alert = NSAlert()
        alert.messageText = "Full Disk Access Required"
        alert.informativeText = """
            The destination folder is protected by macOS. Finder Toolbox needs Full Disk Access to move files into it.

            Open System Settings → Privacy & Security → Full Disk Access and enable Finder Toolbox, then try the drop again.

            (In-place renames via the hotkey continue to work without this permission.)
            """
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            PermissionsManager.shared.openSystemSettingsForFullDiskAccess()
        }
    }

    // Shown when Automation permission for Finder has been denied.
    static func showPermissionDenied() {
        let alert = NSAlert()
        alert.messageText = "Automation Permission Required"
        alert.informativeText = """
            Finder Toolbox needs permission to control Finder in order to rename your selected files.

            Open System Settings → Privacy & Security → Automation and enable Finder for Finder Toolbox.
            """
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")

        if runModalActivated(alert) == .alertFirstButtonReturn {
            PermissionsManager.shared.openSystemSettings()
        }
    }

    // MARK: - Private

    private static func makeScrollableTextView(content: String) -> NSScrollView {
        let scrollView = NSScrollView(
            frame: NSRect(x: 0, y: 0, width: scrollableWidth, height: scrollableHeight)
        )
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.borderType = .bezelBorder

        let contentSize = scrollView.contentSize
        let textView = NSTextView(frame: NSRect(origin: .zero, size: contentSize))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.string = content

        textView.minSize = NSSize(width: 0, height: contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        return scrollView
    }
}

private extension String {
    var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}
