import Foundation

/// Fixed paths and tunables. The backup destination is the user's one
/// location setting (see Destination); everything else lives in standard
/// macOS locations. State files are never kept in the destination, because
/// `--cleanup` deletes anything there that osxphotos didn't put there.
enum Config {
    static let appSupportDir = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Kept")
    static let logDir = FileManager.default
        .urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appending(path: "Logs/Kept")

    static var exportDBURL: URL { appSupportDir.appending(path: "export.db") }
    static var reportURL: URL { appSupportDir.appending(path: "report.csv") }
    static var historyURL: URL { appSupportDir.appending(path: "runs.json") }
    static var lockFileURL: URL { appSupportDir.appending(path: ".backup.pid") }

    /// "1.0", from the bundle. Falls back for `swift run` / test binaries.
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    /// "7", the build number, from the bundle.
    static var appBuild: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    /// The commit a development build was made from, "9114b74", with a "+"
    /// after it when the working tree had changes of its own. build.sh writes
    /// it into every bundle that isn't a release, so nil means a release.
    static var developmentBuild: String? {
        Bundle.main.object(forInfoDictionaryKey: "KeptDevelopmentBuild") as? String
    }

    /// What Settings → Advanced shows beside "Version:", a line each: which
    /// Kept this is and where it came from, whether it's a development build,
    /// and the osxphotos inside it.
    static var versionLines: [String] {
        #if KEPT_APP_STORE
        let isAppStore = true
        #else
        let isAppStore = false
        #endif
        return versionLines(
            version: appVersion, build: appBuild, isAppStore: isAppStore,
            developmentBuild: developmentBuild, osxphotos: osxphotosVersion)
    }

    static func versionLines(
        version: String, build: String?, isAppStore: Bool,
        developmentBuild: String?, osxphotos: String?
    ) -> [String] {
        var kept = "Kept \(version)"
        if let build { kept += " (\(build))" }
        kept += isAppStore ? ", Mac App Store" : ", direct download"
        var lines = [kept]
        if let developmentBuild {
            let changed = developmentBuild.hasSuffix("+")
            let commit = changed ? String(developmentBuild.dropLast()) : developmentBuild
            var line = "Development build"
            if !commit.isEmpty { line += " from \(commit)" }
            if changed { line += ", with uncommitted changes" }
            lines.append(line)
        }
        if let osxphotos { lines.append("osxphotos \(osxphotos)") }
        return lines
    }

    /// Version of the bundled osxphotos, read from the wheel's dist-info
    /// directory name rather than by running the interpreter, which would cost
    /// a second or more every time Settings opens.
    ///
    /// Computed once: the lookup walks 167 directory entries at ~0.76ms, and it
    /// was being called from a view body — filesystem I/O on every render of the
    /// Advanced tab, for a value that cannot change while the app is running.
    static let osxphotosVersion: String? = readOSXPhotosVersion()

    private static func readOSXPhotosVersion() -> String? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let lib = resources.appending(path: "python/lib")
        guard let pythonDirs = try? FileManager.default.contentsOfDirectory(
            at: lib, includingPropertiesForKeys: nil) else { return nil }
        for pythonDir in pythonDirs {
            let sitePackages = pythonDir.appending(path: "site-packages")
            let entries = (try? FileManager.default.contentsOfDirectory(
                atPath: sitePackages.path)) ?? []
            for entry in entries
            where entry.hasPrefix("osxphotos-") && entry.hasSuffix(".dist-info") {
                return String(entry.dropFirst("osxphotos-".count).dropLast(".dist-info".count))
            }
        }
        return nil
    }

    /// Kept's launcher for osxphotos, which keeps the export from following
    /// a link in the backup folder (Python/kept_export.py).
    static var exportGuard: URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let script = resources.appending(path: "kept_export.py")
        return FileManager.default.fileExists(atPath: script.path) ? script : nil
    }

    /// The bundled interpreter; osxphotos runs through `exportGuard`.
    static var bundledPython: URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let python = resources.appending(path: "python/bin/python3")
        return FileManager.default.isExecutableFile(atPath: python.path) ? python : nil
    }

    /// Where Photos puts a new library, for when macOS doesn't say which
    /// library is the System Photo Library (PhotosLibrary).
    static let defaultPhotosLibrary = "~/Pictures/Photos Library.photoslibrary"

    /// Default Photos library location, used only as a permission probe.
    /// Libraries can live elsewhere; when this file doesn't exist the probe
    /// is skipped and a real run surfaces any permission problem loudly.
    static let photosLibraryProbePath =
        ("~/Pictures/Photos Library.photoslibrary/database/Photos.sqlite" as NSString)
        .expandingTildeInPath

    /// True inside Xcode's test host: the app, launched only so XCTest can
    /// load the tests into it (main.swift starts nothing of Kept's then).
    static var isTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    static let minFreeGB = 20
    static let mountTimeoutSecs = 60
    static let probeTimeoutSecs: TimeInterval = 15
    /// The second, longer probe of a share that didn't answer the first, before
    /// it's force-unmounted. A NAS spinning its disks up after a night asleep
    /// can take this long.
    static let slowProbeTimeoutSecs: TimeInterval = 60
    /// How long a file-system call on the backup folder (an existence check,
    /// free space) may take before the folder counts as not responding.
    static let volumeCallTimeoutSecs: TimeInterval = 30
    /// The cleanup helper's deadlines: deleting expired removed photos, and
    /// removing the folders an export emptied.
    static let expiryTimeoutSecs: TimeInterval = 30 * 60
    static let emptyFoldersTimeoutSecs: TimeInterval = 5 * 60
    /// What a wake gives the network before anything tries the share, and
    /// what a scheduled backup waits when it fires late, after a sleep.
    static let wakeGraceSecs: TimeInterval = 30
    /// The spot-check after each unattended backup (production review C2):
    /// how many files already in the backup it compares with the library,
    /// how long it may spend comparing, and when it's killed, which allows
    /// for reading the library first. 20 a night covers the backup's
    /// 100,000-odd files in the long run, at random, not a sweep.
    static let spotCheckCount = 20
    static let spotCheckBudgetSecs: TimeInterval = 5 * 60
    static let spotCheckTimeoutSecs: TimeInterval = 10 * 60
    static let exportAttempts = 2
    static let logRetentionDays = 30
    /// Runs kept in runs.json. Everything that reads history looks at the
    /// recent end of it — the eight recent backups, the last success, whether
    /// this scheduled slot was serviced — so a long tail was storage without a
    /// reader. The run logs are pruned on their own schedule (logRetentionDays)
    /// and are the place to look for anything older.
    static let historyLimit = 50
    /// Lines kept for the popover's Live log disclosure.
    static let logTailLines = 6
    /// How often the run log gets a timestamped progress mark. Five minutes is
    /// ~11 lines on a healthy 55-minute run and ~78 on a bad six-hour one —
    /// enough to locate a stall, not enough to bury the output.
    static let progressMarkIntervalSecs = 300

    /// Quiet period after a real attempt before catch-up will try again, so a
    /// persistently unreachable NAS cannot turn every wake into a failed run.
    /// Also the gap between automatic retries after a failure.
    static let catchUpCooldownSecs: TimeInterval = 3600

    /// Automatic re-attempts after a failed run, per scheduled slot.
    ///
    /// Deliberately small. Retrying covers the transient case — a share that
    /// was briefly unreachable — but a backup that keeps failing needs a person
    /// looking at it, and an unattended loop would just bury that in a longer
    /// column of red dots.
    static let maxFailureRetries = 2

    /// Every attempt a slot gets, from any trigger: the first, plus the
    /// retries. Catch-up on wake and plug-in counts against it too.
    static let maxAttemptsPerSlot = 1 + maxFailureRetries

    /// Kill an export that has produced no output at all for this long.
    ///
    /// Not a cap on how long a run may take: the 6.5-hour run of 2026-07-30 was
    /// emitting lines throughout and must not be killed. This catches the run
    /// of 2026-07-31, which printed its banner and then blocked for 37 hours on
    /// 0.86s of CPU. Generous because osxphotos is legitimately silent while it
    /// reads a large library before the first export line.
    static let exportStallTimeoutSecs = 1800
    /// Runs listed under Recent backups: a week of normal nights, without
    /// growing the panel taller than everything above it.
    static let recentRunsShown = 8

    static func ensureDirectories() {
        try? FileManager.default.createDirectory(
            at: appSupportDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            at: logDir, withIntermediateDirectories: true)
    }
}
