import Foundation
import Synchronization

/// The App Sandbox's way into the backup folder.
///
/// A sandboxed Kept can open the folder only while it holds the access the
/// folder's security-scoped bookmark gives (`Destination.bookmark`). What
/// Kept starts gets it too: measured 2026-11-18, the bundled interpreter and
/// Kept's own helper modes, started by a sandboxed app, wrote into a folder
/// chosen in its panel without resolving anything themselves.
///
/// Outside the sandbox this does nothing: the direct download reaches the
/// folder by its path and the permissions macOS asked for.
enum DestinationAccess {
    private static let held = Mutex<(bookmark: Data, url: URL)?>(nil)

    /// Opens the folder, and returns why it couldn't, or nil. `fresh`
    /// resolves the bookmark again even when Kept already holds it, which a
    /// backup does: a share that went away and came back is a new mount.
    ///
    /// Never mounts and never shows a dialog. While a share is away the
    /// bookmark doesn't resolve ("The file doesn't exist"), so a backup
    /// reconnects first (BackupEngine.ensureMount).
    ///
    /// It reads the disk, so call it where a share that stopped answering
    /// can't hold up anything else.
    @discardableResult
    static func open(_ destination: Destination, fresh: Bool = false) -> String? {
        guard Distribution.isSandboxed else { return nil }
        guard let bookmark = destination.bookmark else {
            return "no bookmark was saved with the backup folder"
        }
        return held.withLock { held in
            if !fresh, held?.bookmark == bookmark { return nil }
            var stale = false
            let url: URL
            do {
                url = try URL(
                    resolvingBookmarkData: bookmark,
                    options: [.withSecurityScope, .withoutUI, .withoutMounting],
                    bookmarkDataIsStale: &stale)
            } catch {
                return error.localizedDescription
            }
            // The bookmark follows a folder that's renamed or moved. The
            // backup doesn't: it's the saved path every other check is about.
            guard realPath(url.path) == destination.path else {
                return "the bookmark leads to \(url.path), not \(destination.path)"
            }
            guard url.startAccessingSecurityScopedResource() else {
                return "macOS refused the bookmark for \(url.path)"
            }
            held?.url.stopAccessingSecurityScopedResource()
            held = (bookmark, url)
            return nil
        }
    }

    private static func realPath(_ path: String) -> String {
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(path, &resolved) != nil ? String(cString: resolved) : path
    }
}
