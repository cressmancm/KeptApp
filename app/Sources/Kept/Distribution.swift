import Foundation

/// Which Kept this is: the direct download, or the Mac App Store flavor
/// (`KEPT_APP_STORE`, set by build.sh), which runs in the App Sandbox.
///
/// Most code asks `isAppStore` at run time, so both paths compile and are
/// tested in every build. `#if KEPT_APP_STORE` is only for what the store
/// flavor must not contain.
enum Distribution {
    #if KEPT_APP_STORE
    static let isAppStore = true
    #else
    static let isAppStore = false
    #endif

    /// Whether this process is in the App Sandbox, as macOS reports it.
    static let isSandboxed =
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    /// What the daily check and the keychain key are named after. The direct
    /// download's names are fixed. The App Store flavor's follow its bundle
    /// identifier, so a test build with an identifier of its own (build.sh)
    /// never touches the installed Kept's.
    static let identifier: String = {
        let fixed = "com.chipcressman.Kept"
        return isAppStore ? Bundle.main.bundleIdentifier ?? fixed : fixed
    }()
}

/// The user's home folder, the real one. In the App Sandbox the usual calls
/// (`homeDirectoryForCurrentUser`, `NSHomeDirectory`, a `~` expanded) all give
/// Kept's container, and the Photos library and the folders a backup must
/// never be in are in neither.
enum UserHome {
    static let url: URL = {
        if let account = getpwuid(getuid()), let dir = account.pointee.pw_dir {
            return URL(filePath: String(cString: dir), directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }()

    /// Expands a leading `~` against the real home.
    static func expanding(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        return url.path + path.dropFirst()
    }
}
