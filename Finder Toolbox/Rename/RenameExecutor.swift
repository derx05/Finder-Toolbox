import Foundation

actor RenameExecutor {
    private let bridge = FinderBridge()

    /// A fully-resolved rename plan: every selected item plus, in `.recursive`
    /// mode, every (non-hidden) descendant, with conflict-resolved target names
    /// and the path each item will live at after the whole batch completes.
    struct Plan: Sendable {
        let renames: [PlannedRename]
        /// File-only count (excludes directory self-renames). Used for the
        /// threshold confirmation prompt in recursive mode.
        let fileCount: Int
        /// Folder-self count for folders actually included in `renames`.
        /// When the active `FolderRenameScope` is `.filesOnly` this is 0
        /// even if the selection contained folders.
        let folderCount: Int
        /// Folders that were encountered (in the selection or via recursive
        /// descent), regardless of whether they'll actually be renamed.
        /// Drives the "selection contains N folders" prompt so the
        /// dialog can fire even when `.filesOnly` suppressed the folder
        /// renames from `renames`.
        let foldersInSelection: Int
        /// PDFs whose date couldn't be resolved silently. `AppController`
        /// drives the user prompt against this list and then calls
        /// `applyPdfResolutions` to finalize the plan before `execute`.
        let pdfDecisions: [PdfPendingDecision]

        var isEmpty: Bool { renames.isEmpty }
    }

    struct PlannedRename: Sendable {
        let originalURL: URL
        let newName: String
        /// Path the item will occupy after every rename in the batch has run.
        /// Used to build undo records — survives ancestor folder renames.
        let finalURL: URL
        let isDirectory: Bool
    }

    /// Plans without executing. Lets the caller display a confirmation
    /// (file count) before committing.
    func plan(folderMode: FolderMode, renameFolders: FolderRenameScope = .filesAndFolders) async throws -> Plan {
        let urls = try await bridge.selectedFileURLs()
        return buildPlan(from: urls, folderMode: folderMode, renameFolders: renameFolders)
    }

    /// Plan against a caller-supplied URL list rather than Finder's selection.
    /// Used by the drop-target path to plan descendant renames against the
    /// destination location after a folder has been moved/copied.
    func planFor(urls: [URL], folderMode: FolderMode, renameFolders: FolderRenameScope) -> Plan {
        buildPlan(from: urls, folderMode: folderMode, renameFolders: renameFolders)
    }

    func execute(plan: Plan) async -> BatchSummary {
        var renames: [(from: URL, to: String)] = []
        var outcomes: [RenameOutcome] = []

        for item in plan.renames {
            if item.originalURL.lastPathComponent == item.newName {
                outcomes.append(.skipped(item.originalURL, reason: .alreadyCanonical))
                continue
            }
            renames.append((from: item.originalURL, to: item.newName))
        }

        let executed = await bridge.batchRename(renames)

        // Rewrite each .renamed outcome's "to" URL to the final post-batch
        // path. The bridge can't compute this because it doesn't know which
        // ancestor folders are also being renamed.
        let finalByOriginal: [URL: URL] = Dictionary(
            uniqueKeysWithValues: plan.renames.map { ($0.originalURL, $0.finalURL) }
        )
        for outcome in executed {
            switch outcome {
            case .renamed(let from, _):
                outcomes.append(.renamed(from: from, to: finalByOriginal[from] ?? from))
            default:
                outcomes.append(outcome)
            }
        }
        return BatchSummary(outcomes: outcomes)
    }

    /// Drop-target entry point: take arbitrary file URLs (already
    /// materialized from any promises) and the destination folder,
    /// compute canonical filenames using the same logic as the hotkey
    /// path, resolve any name collisions against the target folder, and
    /// hand off to Finder via `moveAndRename` so the result lands in
    /// Finder's undo stack.
    ///
    /// `folderMode` and `renameFolders` are resolved by the caller from
    /// the same prefs the hotkey rename uses, with any "ask" prompts
    /// already answered. `.recursive` re-plans descendant renames at the
    /// destination location *after* the move/copy lands, so the folder
    /// only needs to be touched once on disk.
    ///
    /// PDF ambiguities are accepted silently using the working defaults
    /// (heuristic over metadata, metadata over today). Surfacing the
    /// dialog mid-drag would be jarring — the drop UI is supposed to be
    /// a fast alternative path, not a modal one. A future enhancement
    /// could surface decisions in the end-of-drop summary instead.
    /// Result of `executeDrop`: the user-facing summary plus the action
    /// list undo needs to reverse the operation. Undo for drops can't be
    /// expressed as a flat list of renames: a moved file has to go back
    /// to its original folder, a copy has to be trashed, and only
    /// in-place renames are reversed by renaming alone.
    struct DropResult: Sendable {
        let summary: BatchSummary
        let undoActions: [BatchAction]
    }

    func executeDrop(
        urls: [URL],
        into targetFolder: URL,
        operation: DropOperation,
        folderMode: FolderMode,
        renameFolders: FolderRenameScope
    ) async -> DropResult {
        guard !urls.isEmpty else { return DropResult(summary: BatchSummary(outcomes: []), undoActions: []) }

        // For .move, items whose source parent already equals the target
        // folder are routed to a rename-only path. Finder's `move … to
        // folder …` verb to the same folder is at best a no-op and at
        // worst — on SMB volumes — fails outright with "operation can't
        // be completed". For .copy we always go through the cross-folder
        // path (a same-folder copy still has to duplicate the file).
        var sameFolderRenames: [(from: URL, to: String, originalName: String)] = []
        struct CrossItem {
            let source: URL
            let targetFolder: URL
            let newName: String
            let isDir: Bool
        }
        var crossFolderItems: [CrossItem] = []
        // Names already handed out, per destination folder. Usually there is
        // only the drop target, but a folder dropped onto itself is renamed
        // in its parent instead (see `DropPathRelation`).
        var claimedByFolder: [String: Set<String>] = [:]
        var outcomes: [RenameOutcome] = []
        var undoActions: [BatchAction] = []
        var droppedPdfDecisions: [PdfPendingDecision] = []

        // Folders whose descendants need renaming after the top-level
        // move/copy lands. Stored as (destinationURL) — the folder's
        // post-move location, where we'll plan + execute against.
        var recursiveFolderDestinations: [URL] = []

        for url in urls {
            let isDir = isDirectory(url)

            // Column view moves a Finder window's target to the selected
            // folder, so the overlay can name a folder that is itself being
            // dragged. Dropping a folder on itself means "rename it where it
            // is"; dropping it into one of its own descendants is refused
            // outright — it can't succeed, and on network volumes the move
            // fallback used to delete the folder trying.
            let destinationFolder: URL
            switch DropPathRelation.of(url, droppedOn: targetFolder) {
            case .isTarget:
                destinationFolder = url.deletingLastPathComponent()
            case .containsTarget:
                outcomes.append(.failed(url, error: "Can't move “\(url.lastPathComponent)” into a folder inside itself."))
                continue
            case .unrelated:
                destinationFolder = targetFolder
            }

            // Pick the destination leaf name. Folders aren't renamed when
            // the scope is `.filesOnly`; everything else gets the same
            // canonical treatment as the hotkey path.
            let desiredName: String
            if isDir, renameFolders == .filesOnly {
                desiredName = url.lastPathComponent
            } else {
                desiredName = canonicalName(for: url, pdfDecisions: &droppedPdfDecisions)
            }

            // For a same-folder move, the source item still lives at its
            // original name in the target directory. Exclude it from the
            // collision check — otherwise an item whose canonical form
            // equals its current name would collide with itself and the
            // resolver would bump the result to "name 2".
            let inSameFolder = url.deletingLastPathComponent().path == destinationFolder.path
            let ignoreSelf: String? = (operation == .move && inSameFolder) ? url.lastPathComponent : nil
            let claimedKey = destinationFolder.path
            let resolved = resolveConflict(
                target: desiredName,
                in: destinationFolder,
                claimedNames: claimedByFolder[claimedKey, default: []],
                ignoringExistingName: ignoreSelf
            )

            if operation == .move, inSameFolder, url.lastPathComponent == resolved {
                outcomes.append(.skipped(url, reason: .alreadyCanonical))
                // Top-level didn't move/rename, but recursive mode should
                // still descend into the folder in place.
                if isDir, folderMode == .recursive {
                    recursiveFolderDestinations.append(url)
                }
                continue
            }

            claimedByFolder[claimedKey, default: []].insert(resolved)
            if operation == .move, inSameFolder {
                sameFolderRenames.append((from: url, to: resolved, originalName: url.lastPathComponent))
            } else {
                crossFolderItems.append(CrossItem(
                    source: url, targetFolder: destinationFolder,
                    newName: resolved, isDir: isDir
                ))
            }

            if isDir, folderMode == .recursive {
                recursiveFolderDestinations.append(
                    destinationFolder.appendingPathComponent(resolved)
                )
            }
        }

        if !sameFolderRenames.isEmpty {
            let inputs = sameFolderRenames.map { (from: $0.from, to: $0.to) }
            let results = await bridge.batchRename(inputs)
            outcomes.append(contentsOf: results)
            // Reverse-engineer which entries succeeded so the undo list
            // doesn't try to roll back a failed rename.
            for (input, result) in zip(sameFolderRenames, results) {
                if case .renamed(_, let to) = result {
                    undoActions.append(.rename(at: to, restoreName: input.originalName))
                }
            }
        }
        if !crossFolderItems.isEmpty {
            let inputs = crossFolderItems.map { (source: $0.source, targetFolder: $0.targetFolder, newName: $0.newName) }
            let results: [RenameOutcome]
            switch operation {
            case .move:
                results = await bridge.moveAndRename(inputs)
            case .copy:
                results = await bridge.copyAndRename(inputs)
            }
            outcomes.append(contentsOf: results)
            for (item, result) in zip(crossFolderItems, results) {
                guard case .renamed(_, let destURL) = result else { continue }
                switch operation {
                case .move:
                    undoActions.append(.move(
                        currentURL: destURL,
                        originalParent: item.source.deletingLastPathComponent(),
                        originalName: item.source.lastPathComponent
                    ))
                case .copy:
                    undoActions.append(.copy(copyURL: destURL))
                }
            }
        }

        // Recursive descent into each dropped folder at its new location.
        // The top-level entry in the resulting plan will be skipped as
        // "already canonical" (the folder was just renamed by the
        // move/copy above) or excluded entirely under `.filesOnly`, so
        // re-planning here doesn't double-rename the folder.
        //
        // Descendant renames are recorded for undo only on `.move` — on
        // `.copy` the whole copied folder will be trashed by the
        // top-level `.copy` undo action, so individual descendant
        // renames inside it don't need to be (and shouldn't be) reversed.
        for newFolderURL in recursiveFolderDestinations {
            guard FileManager.default.fileExists(atPath: newFolderURL.path) else { continue }
            let recursivePlan = buildPlan(
                from: [newFolderURL],
                folderMode: .recursive,
                renameFolders: renameFolders
            )
            if recursivePlan.isEmpty { continue }
            // Pre-execution map from each planned source URL to its
            // original leaf name. `execute()` returns outcomes whose
            // `from` is the source URL (pre-rename), so we can join.
            let originalNameByURL: [URL: String] = Dictionary(
                uniqueKeysWithValues: recursivePlan.renames.map { ($0.originalURL, $0.originalURL.lastPathComponent) }
            )
            let subSummary = await execute(plan: recursivePlan)
            outcomes.append(contentsOf: subSummary.outcomes)
            if operation == .move {
                for outcome in subSummary.outcomes {
                    if case .renamed(let from, let to) = outcome,
                       let originalName = originalNameByURL[from] {
                        undoActions.append(.rename(at: to, restoreName: originalName))
                    }
                }
            }
        }

        return DropResult(
            summary: BatchSummary(outcomes: outcomes),
            undoActions: undoActions
        )
    }

    /// Reverse the most recent batch. Renames are reversed first so a
    /// move-back of an ancestor folder finds the descendant names already
    /// restored; moves come next; trashing copies last (independent).
    /// Each phase is sorted deepest-first so a child rename or move-back
    /// never finds its parent path stale.
    func reverseLastBatch(_ actions: [BatchAction]) async -> BatchSummary {
        var outcomes: [RenameOutcome] = []

        var renameInputs: [(from: URL, to: String)] = []
        var moveInputs: [(source: URL, targetFolder: URL, newName: String)] = []
        var trashInputs: [URL] = []
        for action in actions {
            switch action {
            case .rename(let at, let restoreName):
                renameInputs.append((from: at, to: restoreName))
            case .move(let currentURL, let originalParent, let originalName):
                moveInputs.append((source: currentURL, targetFolder: originalParent, newName: originalName))
            case .copy(let copyURL):
                trashInputs.append(copyURL)
            }
        }

        renameInputs.sort { $0.from.pathComponents.count > $1.from.pathComponents.count }
        moveInputs.sort { $0.source.pathComponents.count > $1.source.pathComponents.count }

        if !renameInputs.isEmpty {
            outcomes.append(contentsOf: await bridge.batchRename(renameInputs))
        }
        if !moveInputs.isEmpty {
            outcomes.append(contentsOf: await bridge.moveAndRename(moveInputs))
        }
        if !trashInputs.isEmpty {
            outcomes.append(contentsOf: await bridge.trashItems(trashInputs))
        }
        return BatchSummary(outcomes: outcomes)
    }

    // MARK: - Plan construction

    private func buildPlan(from selection: [URL], folderMode: FolderMode, renameFolders: FolderRenameScope) -> Plan {
        var items: [(url: URL, isDir: Bool)] = []
        var seenPaths = Set<String>()

        for url in selection {
            let path = url.path
            guard !seenPaths.contains(path) else { continue }
            seenPaths.insert(path)

            let isDir = isDirectory(url)
            items.append((url, isDir))

            if isDir && folderMode == .recursive {
                for descendant in descendants(of: url) {
                    if seenPaths.insert(descendant.url.path).inserted {
                        items.append(descendant)
                    }
                }
            }
        }

        // Deepest-first: a child must rename before its parent, otherwise the
        // child's parent-path reference becomes stale mid-batch.
        items.sort { $0.url.pathComponents.count > $1.url.pathComponents.count }

        var newNamesByPath: [String: String] = [:]
        var claimedByParent: [String: Set<String>] = [:]
        var fileCount = 0
        var folderCount = 0
        var pdfDecisions: [PdfPendingDecision] = []

        for item in items {
            if item.isDir { folderCount += 1 } else { fileCount += 1 }

            let desired = canonicalName(for: item.url, pdfDecisions: &pdfDecisions)
            let parentURL = item.url.deletingLastPathComponent()
            let parentPath = parentURL.path

            if desired == item.url.lastPathComponent {
                newNamesByPath[item.url.path] = desired
                claimedByParent[parentPath, default: []].insert(desired)
                continue
            }

            let resolved = resolveConflict(
                target: desired,
                in: parentURL,
                claimedNames: claimedByParent[parentPath] ?? []
            )
            newNamesByPath[item.url.path] = resolved
            claimedByParent[parentPath, default: []].insert(resolved)
        }

        // Compute the final post-batch URL by translating ancestor renames.
        // When `renameFolders` is .filesOnly, folder names are dropped from
        // the planned list but their entries in `newNamesByPath` still apply
        // via `translatedPath` — except that here a folder's "new name" is
        // its original name (it wasn't actually renamed), so descendants
        // resolve to their natural parents.
        var planned: [PlannedRename] = []
        planned.reserveCapacity(items.count)
        for item in items {
            if item.isDir && renameFolders == .filesOnly { continue }
            let newName = newNamesByPath[item.url.path] ?? item.url.lastPathComponent
            let parent = item.url.deletingLastPathComponent().path
            let translatedParent = translatedPath(parent, renames: filesOnlyRenameMap(
                newNamesByPath, items: items, renameFolders: renameFolders
            ))
            let final = URL(
                fileURLWithPath: (translatedParent as NSString).appendingPathComponent(newName)
            )
            planned.append(PlannedRename(
                originalURL: item.url,
                newName: newName,
                finalURL: final,
                isDirectory: item.isDir
            ))
        }

        return Plan(
            renames: planned,
            fileCount: fileCount,
            folderCount: renameFolders == .filesOnly ? 0 : folderCount,
            foldersInSelection: folderCount,
            pdfDecisions: pdfDecisions
        )
    }

    /// When `.filesOnly`, drop folder entries from the rename map so
    /// `translatedPath` doesn't substitute new folder names into descendant
    /// paths. Folders aren't being renamed in this mode, so their on-disk
    /// names remain authoritative.
    private func filesOnlyRenameMap(
        _ map: [String: String],
        items: [(url: URL, isDir: Bool)],
        renameFolders: FolderRenameScope
    ) -> [String: String] {
        guard renameFolders == .filesOnly else { return map }
        var trimmed = map
        for item in items where item.isDir {
            trimmed.removeValue(forKey: item.url.path)
        }
        return trimmed
    }

    /// Rebuild a plan with chosen dates substituted in for previously
    /// unresolved PDFs. Callers obtain `resolutions` by running the
    /// `PdfConflictDialog` (or applying the user's settings silently) over
    /// `plan.pdfDecisions` and mapping each original URL to the chosen
    /// `DateComponents`. Items not in the dict keep their original name.
    func applyPdfResolutions(plan: Plan, resolutions: [URL: DateComponents]) -> Plan {
        guard !resolutions.isEmpty else { return plan }

        // Index decisions for cheap lookup of the cached remainder/ext.
        let decisionsByURL: [URL: PdfPendingDecision] = Dictionary(
            uniqueKeysWithValues: plan.pdfDecisions.map { ($0.originalURL, $0) }
        )

        // Reserved-names map keyed by parent dir, seeded with the names
        // every *other* item is already claiming. As we re-resolve, we
        // remove the old name first so the same item doesn't appear to
        // conflict with itself.
        var claimedByParent: [String: Set<String>] = [:]
        for item in plan.renames {
            let parent = item.originalURL.deletingLastPathComponent().path
            claimedByParent[parent, default: []].insert(item.newName)
        }

        var updated = plan.renames
        for (index, item) in updated.enumerated() {
            guard let chosen = resolutions[item.originalURL],
                  let decision = decisionsByURL[item.originalURL] else { continue }

            let parent = item.originalURL.deletingLastPathComponent().path
            var claims = claimedByParent[parent] ?? []
            claims.remove(item.newName)

            let target = FilenameBuilder.canonical(
                date: chosen,
                remainder: decision.remainder,
                extension: decision.ext
            )
            let resolved = resolveConflict(
                target: target,
                in: item.originalURL.deletingLastPathComponent(),
                claimedNames: claims
            )

            claims.insert(resolved)
            claimedByParent[parent] = claims

            // The final URL only changes leaf-side; ancestor folders aren't
            // PDFs so their translated path stays the same.
            let translatedParent = (item.finalURL.deletingLastPathComponent().path as NSString)
            let finalURL = URL(fileURLWithPath: translatedParent.appendingPathComponent(resolved))

            updated[index] = PlannedRename(
                originalURL: item.originalURL,
                newName: resolved,
                finalURL: finalURL,
                isDirectory: item.isDirectory
            )
        }

        return Plan(
            renames: updated,
            fileCount: plan.fileCount,
            folderCount: plan.folderCount,
            foldersInSelection: plan.foldersInSelection,
            pdfDecisions: []  // resolutions consumed
        )
    }

    private func descendants(of folder: URL) -> [(url: URL, isDir: Bool)] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        var out: [(url: URL, isDir: Bool)] = []
        while let url = enumerator.nextObject() as? URL {
            // Skip hidden items: dotfiles and .DS_Store are system noise, not
            // user content, and renaming them tends to upset Finder.
            if url.lastPathComponent.hasPrefix(".") {
                if isDirectory(url) { enumerator.skipDescendants() }
                continue
            }
            out.append((url, isDirectory(url)))
        }
        return out
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return isDir.boolValue
    }

    /// Walks up `path`, replacing each component whose original path appears
    /// in `renames` with its new name. Lets us derive an item's final
    /// post-batch path even when one of its ancestor folders is also renamed.
    private func translatedPath(_ path: String, renames: [String: String]) -> String {
        let ns = path as NSString
        let parent = ns.deletingLastPathComponent
        let leaf: String = {
            if let renamed = renames[path] { return renamed }
            return ns.lastPathComponent
        }()
        if parent.isEmpty || parent == path {
            return leaf.isEmpty ? path : leaf
        }
        let translatedParent = translatedPath(parent, renames: renames)
        return (translatedParent as NSString).appendingPathComponent(leaf)
    }

    // MARK: - Naming

    private func canonicalName(for url: URL, pdfDecisions: inout [PdfPendingDecision]) -> String {
        let ext = url.pathExtension
        var stem = url.deletingPathExtension().lastPathComponent

        if UserDefaults.standard.bool(forKey: DefaultsKeys.cleanupTrimStem) {
            stem = stem.trimmingCharacters(in: .whitespaces)
        }

        // Priority: when the user trusts filenames, a recognisable date prefix
        // wins and content extraction is skipped entirely. The detector still
        // runs (we need the remainder either way), so the cost is one regex
        // pass before the eml/pdf branches.
        if DatePriority.current() == .filenameWins,
           let detected = DateDetector.detect(in: stem) {
            return FilenameBuilder.canonical(date: detected.date, remainder: detected.remainder, extension: ext)
        }

        // .eml: use the date from the email headers rather than the filename or today.
        if ext.lowercased() == "eml",
           UserDefaults.standard.bool(forKey: DefaultsKeys.emlUseDateHeader),
           let emailDate = EmlDateExtractor.extractDate(from: url) {
            // Strip any existing date prefix from the stem so we don't double-date.
            let remainder = DateDetector.detect(in: stem)?.remainder ?? stem
            return FilenameBuilder.canonical(date: emailDate, remainder: remainder, extension: ext)
        }

        // .pdf: invoice-date extraction. May enqueue a decision for the
        // user when the document yields ambiguous candidates.
        if ext.lowercased() == "pdf",
           UserDefaults.standard.bool(forKey: DefaultsKeys.pdfUseContentDate) {
            let remainder = DateDetector.detect(in: stem)?.remainder ?? stem
            if let name = canonicalPdfName(
                url: url,
                remainder: remainder,
                extension: ext,
                decisions: &pdfDecisions
            ) {
                return name
            }
        }

        if let detected = DateDetector.detect(in: stem) {
            return FilenameBuilder.canonical(date: detected.date, remainder: detected.remainder, extension: ext)
        }
        return FilenameBuilder.canonical(date: FilenameBuilder.todayComponents(), remainder: stem, extension: ext)
    }

    private func canonicalPdfName(
        url: URL,
        remainder: String,
        extension ext: String,
        decisions: inout [PdfPendingDecision]
    ) -> String? {
        let allowOCR = UserDefaults.standard.bool(forKey: DefaultsKeys.pdfUseOcrFallback)
        let extracted = PdfDateExtractor.extract(from: url, allowOCR: allowOCR)
        let tolerance = max(0, UserDefaults.standard.integer(forKey: DefaultsKeys.pdfConflictToleranceDays))

        switch (extracted.heuristic, extracted.metadata) {
        case (.some(let heuristic), .some(let metadata)):
            if Self.daysBetween(heuristic, metadata) <= tolerance {
                // Effectively agree — heuristic wins silently.
                return FilenameBuilder.canonical(date: heuristic, remainder: remainder, extension: ext)
            }
            switch PdfConflictBehavior.current() {
            case .preferHeuristic:
                return FilenameBuilder.canonical(date: heuristic, remainder: remainder, extension: ext)
            case .preferMetadata:
                return FilenameBuilder.canonical(date: metadata, remainder: remainder, extension: ext)
            case .ask:
                decisions.append(PdfPendingDecision(
                    originalURL: url, kind: .conflict,
                    heuristic: heuristic, metadata: metadata,
                    remainder: remainder, ext: ext
                ))
                // Working default until the dialog answers. Most invoice
                // documents have the right answer in the body, not the
                // metadata, so heuristic is the lower-risk placeholder.
                return FilenameBuilder.canonical(date: heuristic, remainder: remainder, extension: ext)
            }

        case (.some(let heuristic), .none):
            return FilenameBuilder.canonical(date: heuristic, remainder: remainder, extension: ext)

        case (.none, .some(let metadata)):
            switch PdfNoDateBehavior.current() {
            case .metadata:
                return FilenameBuilder.canonical(date: metadata, remainder: remainder, extension: ext)
            case .today:
                return FilenameBuilder.canonical(date: FilenameBuilder.todayComponents(), remainder: remainder, extension: ext)
            case .ask:
                decisions.append(PdfPendingDecision(
                    originalURL: url, kind: .noDate,
                    heuristic: nil, metadata: metadata,
                    remainder: remainder, ext: ext
                ))
                return FilenameBuilder.canonical(date: metadata, remainder: remainder, extension: ext)
            }

        case (.none, .none):
            return nil  // Fall through to filename-stem detection / today.
        }
    }

    nonisolated private static func daysBetween(_ a: DateComponents, _ b: DateComponents) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let dateA = cal.date(from: a), let dateB = cal.date(from: b) else { return Int.max }
        let comps = cal.dateComponents([.day], from: dateA, to: dateB)
        return abs(comps.day ?? 0)
    }

    /// `ignoringExistingName` excludes a single on-disk name from the
    /// collision check — used when an in-place rename or same-folder
    /// move would otherwise see the source item itself as a conflict
    /// and bump the result to "name 2".
    private func resolveConflict(
        target: String,
        in directory: URL,
        claimedNames: Set<String>,
        ignoringExistingName: String? = nil
    ) -> String {
        let exists: (String) -> Bool = { name in
            if claimedNames.contains(name) { return true }
            if let ignored = ignoringExistingName, name == ignored { return false }
            let url = directory.appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: url.path)
        }
        if !exists(target) { return target }

        let ext = (target as NSString).pathExtension
        let base = (target as NSString).deletingPathExtension

        // Route through `fitting` so appending the counter can't push an
        // already-clamped name back over the filesystem length limit.
        var counter = 2
        while true {
            let candidate = FilenameBuilder.fitting(stem: base, suffix: " \(counter)", ext: ext)
            if !exists(candidate) { return candidate }
            counter += 1
        }
    }
}
