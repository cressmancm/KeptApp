import XCTest

@testable import Kept

/// Production review S3, 2026-10-13: osxphotos makes the date folders and
/// copies each photo by path, so a link planted in the backup folder, a
/// "2026" that's really a folder on this Mac, had photos put there, and with
/// --update overwrote what was there. Kept now runs osxphotos through its own
/// launcher, Python/kept_export.py, which refuses a link at any level of every
/// write. These run osxphotos' own file code under it, with the bundled
/// Python; skipped without one.
final class ExportGuardTests: XCTestCase {
    /// The launcher in this checkout.
    static let source = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Python/kept_export.py")

    private var scratch: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        let made = fm.temporaryDirectory.appending(path: "KeptExportGuard-\(UUID().uuidString)")
        try fm.createDirectory(at: made, withIntermediateDirectories: true)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        scratch = URL(filePath: String(cString: try XCTUnwrap(realpath(made.path, &buffer))))
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: scratch)
    }

    /// Runs `body` in the bundled Python with the launcher installed for
    /// `<scratch>/Mirror`, next to `<scratch>/Documents`, the folder an
    /// attacker would rather the photos went to. Its stdout, with stderr.
    private func python(_ body: String) async throws -> String {
        let python = try ExportArgumentsTests.bundledPython()
        let script = """
            import importlib.util, os, sys, threading, time
            spec = importlib.util.spec_from_file_location("kept_export", sys.argv[1])
            guard = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(guard)
            scratch = sys.argv[2]
            root = os.path.join(scratch, "Mirror")
            outside = os.path.join(scratch, "Documents")
            src = os.path.join(scratch, "photo.jpg")
            guard.install(root)
            from osxphotos.fileutil import FileUtil
            import osxphotos.sidecars as sidecars
            def attempt(label, act):
                try:
                    act()
                    print("allowed", label)
                except OSError as error:
                    print("refused", label)

            """ + body
        let result = await ShellCommand.run(
            python, ["-I", "-B", "-c", script, Self.source.path, scratch.path], timeout: 120)
        return result.stdout + result.stderr
    }

    private func plant() throws {
        let root = scratch.appending(path: "Mirror")
        let outside = scratch.appending(path: "Documents")
        try fm.createDirectory(at: root.appending(path: "2025/01"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appending(path: "taxes.pdf"))
        try Data("JPEG".utf8).write(to: scratch.appending(path: "photo.jpg"))
        // A linked year folder, and a linked photo where --update would
        // overwrite one.
        try fm.createSymbolicLink(at: root.appending(path: "2026"), withDestinationURL: outside)
        try fm.createSymbolicLink(
            at: root.appending(path: "2025/01/IMG_1.jpg"),
            withDestinationURL: outside.appending(path: "taxes.pdf"))
    }

    private func outsideIsUntouched(file: StaticString = #filePath, line: UInt = #line) throws {
        let outside = scratch.appending(path: "Documents")
        XCTAssertEqual(
            try fm.contentsOfDirectory(atPath: outside.path), ["taxes.pdf"], file: file, line: line)
        XCTAssertEqual(
            try String(contentsOf: outside.appending(path: "taxes.pdf"), encoding: .utf8), "secret",
            file: file, line: line)
    }

    func testEveryWriteThroughAPlantedLinkIsRefused() async throws {
        try plant()
        let output = try await python("""
            attempt("copy", lambda: FileUtil.copy(src, os.path.join(root, "2026/10/IMG.jpg")))
            attempt("makedirs", lambda: FileUtil.makedirs(os.path.join(root, "2026/10/14"), exist_ok=True))
            attempt("overwrite", lambda: FileUtil.copy(src, os.path.join(root, "2025/01/IMG_1.jpg")))
            attempt("utime", lambda: FileUtil.utime(os.path.join(root, "2025/01/IMG_1.jpg"), (0, 0)))
            attempt("rename", lambda: FileUtil.rename(src, os.path.join(root, "2026/IMG.jpg")))
            attempt("sidecar", lambda: sidecars.open(os.path.join(root, "2026/IMG.jpg.xmp"), "w"))
            attempt("open", lambda: open(os.path.join(root, "2026/IMG.jpg"), "w"))
            attempt("climb", lambda: FileUtil.copy(src, os.path.join(root, "2025/../2026/IMG.jpg")))
            """)
        for label in ["copy", "makedirs", "overwrite", "utime", "rename", "sidecar", "open", "climb"] {
            XCTAssertTrue(output.contains("refused \(label)\n"), "\(label): \(output)")
        }
        XCTAssertTrue(output.contains("Kept: 2026 in the backup folder is a link"), output)
        try outsideIsUntouched()
        XCTAssertTrue(fm.fileExists(atPath: scratch.appending(path: "photo.jpg").path))
    }

    /// What a backup does, still done: folders, copies, times, renames,
    /// sidecars and removals.
    func testAnOrdinaryExportStillWorks() async throws {
        try plant()
        let output = try await python("""
            day = os.path.join(root, "2024/05/06")
            attempt("makedirs", lambda: FileUtil.makedirs(day, exist_ok=True))
            attempt("copy", lambda: FileUtil.copy(src, os.path.join(day, "IMG_2.jpg")))
            attempt("copy into folder", lambda: FileUtil.copy(src, day))
            attempt("utime", lambda: FileUtil.utime(os.path.join(day, "IMG_2.jpg"), (1e9, 1e9)))
            attempt("rename", lambda: FileUtil.rename(os.path.join(day, "IMG_2.jpg"), os.path.join(day, "IMG_3.jpg")))
            attempt("sidecar", lambda: sidecars.open(os.path.join(day, "IMG_3.jpg.xmp"), "w").write("<x/>"))
            attempt("unlink", lambda: FileUtil.unlink(os.path.join(day, "photo.jpg")))
            attempt("elsewhere", lambda: FileUtil.copy(src, os.path.join(scratch, "copy.jpg")))
            print("mtime", int(os.stat(os.path.join(day, "IMG_3.jpg")).st_mtime))
            """)
        for label in [
            "makedirs", "copy", "copy into folder", "utime", "rename", "sidecar", "unlink", "elsewhere",
        ] {
            XCTAssertTrue(output.contains("allowed \(label)\n"), "\(label): \(output)")
        }
        XCTAssertTrue(output.contains("mtime 1000000000"), output)
        let day = scratch.appending(path: "Mirror/2024/05/06")
        XCTAssertEqual(
            Set(try fm.contentsOfDirectory(atPath: day.path)), ["IMG_3.jpg", "IMG_3.jpg.xmp"])
        XCTAssertEqual(try String(contentsOf: day.appending(path: "IMG_3.jpg"), encoding: .utf8), "JPEG")
        try outsideIsUntouched()
    }

    /// Found 2026-11-21 on a new backup to a NAS: the launcher's copy left
    /// each file with the date of copying, the share reported that date about
    /// 2 seconds later once the file was closed, and `--update` copied 35,296
    /// of 66,081 files again the next night. The copy keeps the original's
    /// date, as the copy it replaced did, both onto a new name and over an
    /// old copy.
    func testACopyKeepsTheOriginalsDate() async throws {
        try plant()
        let output = try await python("""
            os.utime(src, (1.2e9, 1.1e9))
            day = os.path.join(root, "2024/05/06")
            FileUtil.makedirs(day, exist_ok=True)
            FileUtil.copy(src, os.path.join(day, "IMG_2.jpg"))
            print("new", int(os.stat(os.path.join(day, "IMG_2.jpg")).st_mtime))
            FileUtil.copy(src, day)
            print("into folder", int(os.stat(os.path.join(day, "photo.jpg")).st_mtime))
            os.utime(src, (1.2e9, 1.15e9))
            FileUtil.copy(src, os.path.join(day, "IMG_2.jpg"))
            print("again", int(os.stat(os.path.join(day, "IMG_2.jpg")).st_mtime))
            """)
        XCTAssertTrue(output.contains("new 1100000000\n"), output)
        XCTAssertTrue(output.contains("into folder 1100000000\n"), output)
        XCTAssertTrue(output.contains("again 1150000000\n"), output)
        try outsideIsUntouched()
    }

    /// The race a check before the export couldn't close: the year folder
    /// swapped for a link and back, over and over, while photos are copied
    /// into it. Not one lands outside.
    func testASwapDuringTheExportSendsNothingOutside() async throws {
        try plant()
        try fm.removeItem(at: scratch.appending(path: "Mirror/2026"))
        let output = try await python("""
            year = os.path.join(root, "2026")
            real = os.path.join(scratch, "real-2026")
            os.makedirs(os.path.join(real, "10"))
            # So a copy that went through the link would land.
            os.makedirs(os.path.join(outside, "10"))
            done = threading.Event()
            def swap():
                # The attacker, so not held to the guard's rules.
                with guard._Ours():
                    while not done.is_set():
                        os.symlink(outside, year)
                        time.sleep(0.0002)
                        os.unlink(year)
                        os.rename(real, year)
                        time.sleep(0.0002)
                        os.rename(year, real)
            swapper = threading.Thread(target=swap)
            swapper.start()
            # Until both have happened plenty, so the race was really run:
            # how the two threads interleave differs from run to run.
            copied = refused = n = 0
            while (copied < 50 or refused < 50) and n < 50000:
                n += 1
                try:
                    FileUtil.copy(src, os.path.join(year, "10", f"IMG_{n}.jpg"))
                    copied += 1
                except OSError:
                    refused += 1
            done.set()
            swapper.join()
            print("copied", copied, "refused", refused)
            """)
        XCTAssertTrue(output.contains("copied"), output)
        XCTAssertFalse(output.contains("copied 0 "), output)
        XCTAssertFalse(output.hasSuffix("refused 0\n"), output)
        let landed = try fm.contentsOfDirectory(atPath: scratch.appending(path: "Documents/10").path)
        XCTAssertEqual(landed, [], output)
        let kept = try fm.contentsOfDirectory(atPath: scratch.appending(path: "real-2026/10").path)
        XCTAssertFalse(kept.isEmpty, output)
    }

    /// The launcher runs osxphotos itself, as `-m osxphotos` did.
    func testOsxphotosRunsThroughTheLauncher() async throws {
        let python = try ExportArgumentsTests.bundledPython()
        let root = scratch.appending(path: "Mirror")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let result = await ShellCommand.run(
            python, ["-I", "-B", Self.source.path, root.path, "--version"], timeout: 120)
        XCTAssertEqual(result.status, 0, result.stdout + result.stderr)
        XCTAssertTrue(result.stdout.contains("osxphotos"), result.stdout)
    }

    // MARK: - What Kept makes of it

    /// A refused link fails the backup with its own message, and isn't tried
    /// again: the link would still be there.
    func testARefusedLinkFailsTheBackupWithoutARetry() async throws {
        let count = scratch.appending(path: "count")
        let python = scratch.appending(path: "python")
        try """
            #!/bin/sh
            echo x >> "\(count.path)"
            echo "Kept: 2026 in the backup folder is a link. Not following it." >&2
            exit \(BackupEngine.linkRefusedStatus)
            """.write(to: python, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let folder = scratch.appending(path: "Backup")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let engine = BackupEngine(
            python: python, exportGuard: Self.source, workingDirectory: scratch)
        nonisolated(unsafe) let log = try RunLog(in: scratch.appending(path: "logs"))
        do {
            _ = try await engine.runExport(
                Destination.from(folder: folder), log, onProgress: { _ in }, onLogTail: { _ in })
            XCTFail("A refused link was a success")
        } catch let error as BackupError {
            XCTAssertEqual(error.kind, .setupFailed)
            XCTAssertEqual(error.message, BackupEngine.linkRefusedMessage)
        }
        XCTAssertEqual(try String(contentsOf: count, encoding: .utf8), "x\n")
    }

    /// osxphotos takes each file's size and date from its folder's listing,
    /// which on a Mac cost a request per file (2026-12-08). The launcher
    /// reads the folder in one request. What it reports has to be what the
    /// share reports file by file, or --update copies photos again.
    func testAFolderReadInOneRequestSaysWhatEachFileDoes() async throws {
        let output = try await python("""
            import stat
            folder = os.path.join(root, "2026", "12", "08")
            os.makedirs(os.path.join(folder, "Folder"))
            os.makedirs(outside, exist_ok=True)
            for number in range(3000):
                with open(os.path.join(folder, f"IMG_{number:04}.HEIC"), "wb") as file:
                    file.write(b"x" * (number % 7))
            os.utime(os.path.join(folder, "IMG_0001.HEIC"), ns=(1_100_000_000_123_456_789,) * 2)
            os.utime(os.path.join(folder, "IMG_0002.HEIC"), (-86400.5, -86400.5))
            with open(os.path.join(folder, "Señor café.jpg.xmp"), "w") as file:
                file.write("sidecar")
            os.symlink(os.path.join(folder, "IMG_0001.HEIC"), os.path.join(folder, "link to file"))
            os.symlink(outside, os.path.join(folder, "link to folder"))
            os.symlink("nowhere", os.path.join(folder, "broken link"))
            def described(entry, status):
                kind = stat.S_IFMT(status.st_mode)
                return (kind, status.st_size if kind == stat.S_IFREG else 0, int(status.st_mtime),
                        status.st_mtime_ns, entry.is_dir(), entry.is_file(), entry.is_symlink(),
                        entry.is_dir(follow_symlinks=False), entry.is_file(follow_symlinks=False),
                        entry.path)
            listing = guard._scandir(folder)
            print("in one request", isinstance(listing, guard._Listing))
            with listing:
                ours = {entry.name: described(entry, entry.stat(follow_symlinks=False))
                        for entry in listing}
            with os.scandir(folder) as listing:
                theirs = {entry.name: described(entry, entry.stat(follow_symlinks=False))
                          for entry in listing}
            print("entries", len(ours), "same", ours == theirs)
            print("elsewhere", type(guard._scandir(outside)).__name__)
            from osxphotos.stat_cache import DirectoryStatCache
            from osxphotos.fileutil import FileUtilMacOS
            cache = DirectoryStatCache()
            name = os.path.join(folder, "IMG_0001.HEIC")
            asked = []
            list_folder = guard._list_folder
            def counted(folder):
                asked.append(folder)
                return list_folder(folder)
            guard._list_folder = counted
            cache.exists(name)
            print("osxphotos reads it that way", asked == [folder])
            print("signature", cache.file_sig(name) == FileUtilMacOS.file_sig(name),
                  cache.file_sig(name)[1:])
            print("missing", cache.stat(os.path.join(folder, "IMG_9999.HEIC")))
            """)
        XCTAssertEqual(output.split(separator: "\n").map(String.init), [
            "in one request True",
            "entries 3005 same True",
            "elsewhere ScandirIterator",
            "osxphotos reads it that way True",
            "signature True (1, 1100000000)",
            "missing None",
        ])
    }

    /// A share that can't list a folder in one request is read the way it
    /// was before.
    func testAFolderThatCantBeReadInOneRequestIsReadTheOldWay() async throws {
        let output = try await python("""
            os.makedirs(os.path.join(root, "2026"))
            with open(os.path.join(root, "2026", "IMG_1.jpg"), "w") as file:
                file.write("photo")
            def unsupported(folder):
                raise OSError(45, "Operation not supported")
            guard._list_folder = unsupported
            with guard._scandir(os.path.join(root, "2026")) as listing:
                print(type(listing).__name__, [entry.name for entry in listing])
            print(sorted(folder[len(root):] for folder, _, _ in guard._walk(root)))
            """)
        XCTAssertEqual(output.split(separator: "\n").map(String.init), [
            "ScandirIterator ['IMG_1.jpg']",
            "['', '/2026']",
        ])
    }

    /// The cleanup read the backup folder twice, the second time with a
    /// request per file (2026-12-07: 6.5 and 13 minutes). It now reads it
    /// once. The files it keeps and the files it acts on have to be the ones
    /// osxphotos' own code picks.
    func testTheCleanupReadsTheBackupFolderOnceAndPicksTheSameFiles() async throws {
        let output = try await python("""
            import importlib, pathlib
            export = importlib.import_module("osxphotos.cli.export")
            os.makedirs(outside, exist_ok=True)
            with open(os.path.join(outside, "taxes.pdf"), "w") as file:
                file.write("secret")
            for name in ("2025/01/02/IMG_1.jpg", "2025/01/02/IMG_1.jpg.xmp", "2025/01/02/Gone.jpg",
                         "2025/01/02/Gone.jpg.xmp", "2025/01/02/.DS_Store", "2026/Señor.heic",
                         "Removed from Photos/2024/Old.jpg", ".hidden/inside.jpg", "@eaDir/thumb.jpg",
                         "note.keep"):
                os.makedirs(os.path.dirname(os.path.join(root, name)), exist_ok=True)
                with open(os.path.join(root, name), "w") as file:
                    file.write("x")
            os.makedirs(os.path.join(root, "2025", "empty"))
            os.symlink(outside, os.path.join(root, "2025", "linked folder"))
            os.symlink(os.path.join(outside, "taxes.pdf"), os.path.join(root, "2025", "linked file"))
            os.symlink("nowhere", os.path.join(root, "2025", "broken link"))
            with open(os.path.join(root, ".osxphotos_keep"), "w") as file:
                file.write("/Removed from Photos\\n@eaDir\\n.*\\n")
            exported = [os.path.join(root, name) for name in
                        ("2025/01/02/IMG_1.jpg", "2025/01/02/IMG_1.jpg.xmp", "2026/SEÑOR.heic")]

            # What osxphotos' own code picks: its two loops, as written.
            reads = []
            list_folder = guard._list_folder
            def counted(folder):
                reads.append(folder)
                return list_folder(folder)
            guard._list_folder = counted
            def theirs():
                files, folders = [], []
                matcher = export.osxphotos.gitignorefile.parse_pattern_list(
                    ["/Removed from Photos", "@eaDir", ".*", "*.keep"], pathlib.Path(root))
                for folder, names, others in os.walk(root):
                    folders += [os.path.join(folder, n) for n in names
                                if matcher(pathlib.Path(folder, n), is_dir=True)]
                    files += [os.path.join(folder, n) for n in others
                              if matcher(pathlib.Path(folder, n), is_dir=False)]
                keepers = {export.normalize_fs_path(str(name).lower()) for name in exported + files}
                acted = [str(f) for f in pathlib.Path(root).rglob("*")
                         if f.is_file() and export.normalize_fs_path(str(f).lower()) not in keepers
                         and not f.name.startswith(".")]
                return sorted(files), sorted(folders), sorted(acted)
            expected = theirs()

            ran = []
            class Index:
                def get_uuid_for_file(self, name):
                    ran.append(str(name))
                    return None
            del reads[:]
            files, folders = export.collect_files_to_keep(["*.keep"], root)
            first = len(reads)
            export.run_cleanup_command(
                cleanup_command=("true",), dest_path=root, exportdb=Index(),
                files_to_keep=exported + files, dry_run=False, exiftool_path=None,
                on_error=None, verbose=lambda *_, **__: None)
            print("kept the same", (sorted(files), sorted(folders)) == expected[:2])
            print("acted on the same", sorted(ran) == expected[2])
            for name in sorted(ran):
                print(name[len(root):])
            print("folders listed", first, "and again", len(reads) - first)
            print("left as they were", export.os is os, export.pathlib is pathlib)
            print(open(os.path.join(outside, "taxes.pdf")).read(), sorted(os.listdir(outside)))
            """)
        XCTAssertEqual(output.split(separator: "\n").map(String.init), [
            ProgressParser.cleanupStarted,
            "kept the same True",
            "acted on the same True",
            "/2025/01/02/Gone.jpg",
            "/2025/01/02/Gone.jpg.xmp",
            "/2025/linked file",
            "folders listed 10 and again 0",
            "left as they were True True",
            "secret ['taxes.pdf']",
        ])
    }

    /// osxphotos writes a sidecar again when its date isn't the one recorded
    /// as it was written. On a NAS the date read 30 to 60 seconds later by
    /// the next night, so the same 1,490 sidecars were written every night
    /// (2026-12-08). The launcher sets the date, in whole seconds.
    func testASidecarKeepsTheDateItWasWrittenWith() async throws {
        let output = try await python("""
            os.makedirs(os.path.join(root, "2026"))
            os.makedirs(outside, exist_ok=True)
            name = os.path.join(root, "2026", "IMG_1.jpg.xmp")
            before = int(time.time())
            sidecars.SidecarWriter._write_sidecar(None, name, "<xmp/>")
            written = os.stat(name)
            print(open(name).read(), written.st_mtime_ns % 1_000_000_000,
                  before <= written.st_mtime <= time.time())
            elsewhere = os.path.join(outside, "IMG_1.jpg.xmp")
            sidecars.SidecarWriter._write_sidecar(None, elsewhere, "<xmp/>")
            print(open(elsewhere).read())
            """)
        XCTAssertEqual(output.split(separator: "\n").map(String.init), ["<xmp/> 0 True", "<xmp/>"])
    }

    /// osxphotos reads the whole backup folder after the last photo and
    /// prints nothing until it finds a file to move, which the stall watchdog
    /// took for a hang (2026-10-28). The launcher says how far it has got,
    /// and only while it's reading the backup folder for that.
    func testTheCleanupSaysHowFarItHasGot() async throws {
        let output = try await python("""
            os.makedirs(os.path.join(root, "2026", "10", "31"))
            os.makedirs(outside, exist_ok=True)
            guard.CLEANUP_REPORT_SECS = 0
            list(os.walk(root))
            from osxphotos.cli.export import collect_files_to_keep
            collect_files_to_keep(["*.keep"], root)
            list(os.walk(outside))
            """)
        XCTAssertEqual(output.split(separator: "\n").map(String.init), [
            ProgressParser.cleanupStarted,
            "Kept: still checking for deleted photos, 0 min so far. Now reading the backup folder.",
            "Kept: still checking for deleted photos, 0 min so far. Now reading 2026.",
            "Kept: still checking for deleted photos, 0 min so far. Now reading 2026/10.",
            "Kept: still checking for deleted photos, 0 min so far. Now reading 2026/10/31.",
        ])
    }

    func testNoLauncherMeansNoExport() async throws {
        let marker = scratch.appending(path: "python-ran")
        let python = scratch.appending(path: "python")
        try "#!/bin/sh\ntouch \"\(marker.path)\"\n".write(to: python, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let folder = scratch.appending(path: "Backup")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // Named and missing. Not left to Config: hosted in Kept.app (CI's
        // Xcode job), the bundle has one.
        let engine = BackupEngine(
            python: python, exportGuard: scratch.appending(path: "kept_export.py"),
            workingDirectory: scratch)
        nonisolated(unsafe) let log = try RunLog(in: scratch.appending(path: "logs"))
        do {
            _ = try await engine.runExport(
                Destination.from(folder: folder), log, onProgress: { _ in }, onLogTail: { _ in })
            XCTFail("Exported without the launcher")
        } catch let error as BackupError {
            XCTAssertEqual(error.message, "Part of Kept is missing. Reinstall it.")
        }
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
        let tested = await engine.accessTest()
        XCTAssertEqual(tested, "Part of Kept is missing. Reinstall it.")
    }
}
