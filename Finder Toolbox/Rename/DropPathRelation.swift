import Foundation

/// How a dropped item relates to the folder it was dropped on.
///
/// Finder's column view moves a window's `target` to the folder selected in
/// the last column, so the drop overlay can name a folder that is itself
/// part of the drag. Dragging that selected folder onto its own overlay
/// asks to move it into itself; dragging an ancestor column's folder asks to
/// move it into one of its own descendants. Neither can succeed, and the
/// network move path must never be reached with them — see
/// `FinderBridge.crossVolumeMove`.
nonisolated enum DropPathRelation: Equatable, Sendable {
    /// The item is the target folder itself. Treated as "rename in place":
    /// the effective destination becomes the item's parent folder.
    case isTarget
    /// The target folder lives inside the item. Always rejected.
    case containsTarget
    /// Any other relationship — a normal drop.
    case unrelated

    static func of(_ item: URL, droppedOn target: URL) -> DropPathRelation {
        let itemComponents = normalizedComponents(item)
        let targetComponents = normalizedComponents(target)
        if itemComponents == targetComponents { return .isTarget }
        if targetComponents.count > itemComponents.count,
           Array(targetComponents.prefix(itemComponents.count)) == itemComponents {
            return .containsTarget
        }
        return .unrelated
    }

    /// Path components with `.`/`..` and symlinks resolved and trailing
    /// slashes ignored. Compared case-insensitively: the volumes this app
    /// works on (APFS default, SMB shares) are case-insensitive, and a
    /// false "related" verdict only costs a refused drop, whereas a false
    /// "unrelated" verdict can cost data.
    private static func normalizedComponents(_ url: URL) -> [String] {
        resolved(url.standardizedFileURL)
            .pathComponents
            .filter { $0 != "/" }
            .map { $0.precomposedStringWithCanonicalMapping.lowercased() }
    }

    /// `resolvingSymlinksInPath()` leaves a path untouched when it doesn't
    /// exist yet (e.g. a move's intermediate name), which would compare
    /// `/tmp/x/new` unequal to `/private/tmp/x`. Resolve the deepest
    /// existing ancestor and re-append the rest.
    private static func resolved(_ url: URL) -> URL {
        if FileManager.default.fileExists(atPath: url.path) || url.pathComponents.count <= 1 {
            return url.resolvingSymlinksInPath()
        }
        return resolved(url.deletingLastPathComponent())
            .appendingPathComponent(url.lastPathComponent)
    }
}
