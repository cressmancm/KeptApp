# Working on Kept

Thanks for looking. This covers building and running Kept, in Xcode or with the scripts, where Kept keeps its state, and the parts that are awkward to exercise by hand. For how the code fits together, see [ARCHITECTURE.md](ARCHITECTURE.md).

## What you need

- A Mac with Apple silicon. The bundled Python is arm64, and `build.sh` refuses anything else.
- macOS 26 or later.
- Xcode 26 or later. [`.xcode-version`](.xcode-version) holds the minimum, and CI checks it.

## In Xcode

Open `app/Kept.xcodeproj` and use the **Kept** scheme: Run (⌘R) builds and opens the app, Test (⌘U) runs the tests, Profile (⌘I) opens it in Instruments. The first build downloads Python and installs osxphotos into `app/.build/python-env`, which takes a minute or two; after that, the Embed Python phase only does work when the Python or the signing identity changes.

The project uses Xcode's synchronized folders: the **Kept** target builds everything in `app/Sources/Kept`, and **KeptTests** everything in `app/Tests/KeptTests`, so a new file needs no project edit. The app icon is the asset catalog in `Sources/Kept/Assets.xcassets`; after changing the artwork in `app/icon`, run `./make-icon.sh --asset-catalog`.

**Signing.** Out of the box the project signs to run locally, which works but changes with every build, so macOS would ask for Photos access again after each one. Copy `app/Signing.local.xcconfig.example` to `app/Signing.local.xcconfig` (git ignores it) and fill it in:

- **With an Apple Developer team,** put in your team ID. Xcode signs with your Apple Development certificate and makes its own provisioning profile, and the hardened runtime stays on.
- **Without one,** run `./make-cert.sh` and use the "Kept Dev" lines. A self-signed certificate has no Team ID, so these builds go without the hardened runtime, which would otherwise refuse Xcode's debug library and the tests.

**What Run does to your installed Kept.** Xcode's build is another copy of Kept with the same identifier. Opening it quits the Kept in /Applications, unless that one is mid-backup, and both share the same settings, history, and backup folder. When you're done, open your usual copy again, so the daily check points at it. A build signed differently from that copy needs its own Photos access.

**Tests in Xcode run inside the app,** as Xcode does for any app. `main.swift` notices and starts nothing of Kept's own, so a test run never quits your Kept or starts a backup. Two tests skip there: the `--hold-removed` one, which needs the test runner to have a parent process to inspect, and whichever of the two keychain-store tests doesn't match how the app is signed.

## Building with the scripts

Installed and released builds come from the scripts, not from Xcode:

```bash
cd app
./make-cert.sh       # once, unless you have a Developer ID: a self-signed "Kept Dev" certificate
./bundle-python.sh   # once: downloads Python and installs osxphotos from the lock, into .build/python-env
./build.sh           # builds, signs, installs to /Applications, and opens Kept
```

Or, from `app`, `make setup` then `make install`; `make` on its own lists the rest. `make-cert.sh` may ask for your login password; it adds a code-signing certificate trusted for your account only. `bundle-python.sh` checks the Python download against a pinned SHA-256 and installs every package from `python-requirements.lock` with hashes. It reuses `.build/python-env` until the script or the lock changes, then builds it again, and checks the packages against the lock either way (`check-python-lock.py`). `--refresh` rebuilds it regardless.

`build.sh` options:

- `--no-install` builds and signs `.build/Kept.app` and stops there.
- `--debug` makes a debug build a debugger can attach to: in Xcode, Debug → Attach to Process → Kept, or `lldb -n Kept --wait-for` before opening it. It keeps your provisioning profile, so it reads the same keychain item as your installed Kept.
- `--force` installs even while a backup is running. Normally it refuses, because installing kills the backup partway through.
- `KEPT_INSTALL_TO=~/Applications/Kept.app` installs there instead of `/Applications/Kept.app`, so your build doesn't replace the Kept you use. The script replaces what's at that path, so it refuses anything that isn't an absolute path to a `.app`, or that's already there and isn't Kept.
- `KEPT_SIGN_IDENTITY="Name"` signs with that identity and never falls back; `KEPT_SIGN_IDENTITY=-` signs ad-hoc on purpose, as CI does.
- `KEPT_ALLOW_NO_PROFILE=1` builds with a Developer ID but no provisioning profile, which `build.sh` otherwise refuses (see below).

## The Mac App Store flavor

Kept also builds for the Mac App Store, where it runs in the App Sandbox. It's the same source: `Distribution.isAppStore` picks the path at run time, so both flavors compile and are tested in every build.

```bash
cd app
KEPT_APP_STORE=1 ./build.sh    # makes .build/app-store/Kept.app, and never installs it
open .build/app-store/Kept.app
```

- **It has an identifier of its own,** `com.chipcressman.Kept.StoreTest`, so opening it doesn't quit the Kept you use or share its permissions, daily check, or keychain key. macOS asks for its permissions separately.
- **It needs a certificate with a Team ID** (a Developer ID is fine). The sandboxed Python can't take the exemption a self-signed build needs.
- **Its state is in its container:** `~/Library/Containers/com.chipcressman.Kept.StoreTest/Data/Library`, under `Application Support/Kept` and `Logs/Kept`.
- **Quit it when you're done.** It schedules its own backups like any Kept, and setup turns on its login item and daily check. Turn both off in its Settings first.
- **Never give a test build Kept's real identifier and open it** on a Mac that runs the direct download. With the real identifier, the build includes `container-migration.plist`, and the first launch moves that Mac's backup index into the sandbox container.

What differs is in [ARCHITECTURE.md](ARCHITECTURE.md). The entitlements, and what was measured to choose them, are in `app/app-store-entitlements.plist` and `app/python-app-store-entitlements.plist`.

## Testing from the command line

```bash
cd app
swift test
```

The two tests in `ExportArgumentsTests` run osxphotos itself: they use `.build/python-env`, fall back to an installed Kept, and skip when there's neither. Set `KEPT_TEST_PYTHON` to an interpreter to test that one instead. `AppSealTests` checks a real build at `.build/Kept.app`, or the one `KEPT_TEST_APP` names.

New tests must not touch real state. Use `SecurityTests.scratchDefaults(named:for:)` for preferences, a temporary folder for files, and your own service name for keychain items. `EngineTests` shows how to drive the engine with fake commands and a stand-in for osxphotos.

`swift run --package-path app` starts Kept without a bundle. That's enough for the panel and the setup screens, but there are no notifications, login item, or daily check, there's no bundled Python (a backup fails at once), and its preferences are kept apart from the installed app's.

## The parts you can't click

- **Review tools.** In a build from Xcode or a local `build.sh` build, hold Option while opening Settings → Advanced. You can force the panel into any state, force the menubar icon, open any setup screen, and show the warnings, alerts, update row, and notifications that are otherwise hard to reach. Nothing they do is saved. Release builds leave them out.
- **The daily check.** `launchctl kickstart gui/$(id -u)/com.chipcressman.Kept.staleness` makes launchd run it now, which also proves launchd can start it. Running `Kept.app/Contents/MacOS/Kept --staleness-check` yourself does the same work without that proof.
- **Moving deleted photos.** `Kept --hold-removed` refuses to act unless a running Kept backup started it, so run a real backup. Delete a test photo from Photos first, or point Kept at a folder with a stray file in it. `RemovedPhotosTests` covers the moving itself.

## Where Kept keeps its state

| Where | What |
|---|---|
| `~/Library/Application Support/Kept/` | `export.db` (the backup index), `runs.json` (history), `report.csv`, `.backup.pid` |
| `~/Library/Logs/Kept/` | One log per backup, stall samples, `access-test.log` |
| Preferences, `com.chipcressman.Kept` | Settings, the sealed backup folder, setup state |
| Keychain, `com.chipcressman.Kept.settings-seal` | The key that seals the backup folder setting |
| `~/Library/LaunchAgents/com.chipcressman.Kept.staleness.plist` | The daily check |

To start over, use Settings → Advanced → Remove Kept…, which removes all of it and leaves the backup alone. Its checkbox keeps `export.db`. Without that file, the next backup copies the whole library again, which takes hours.

## Signing, and why it matters here

Kept reads the Photos library as files, which macOS allows with the Photos permission's Full Access. The signature declares that it uses Photos (`app-entitlements.plist`): under the hardened runtime, an app that doesn't is refused without macOS asking. macOS ties the grant to the app's signature, so the signature has to stay the same from build to build:

- **A Developer ID**, if you have one, is used automatically, and its builds match the published releases. With its provisioning profile saved as `app/Kept.provisionprofile`, the seal key goes into the data-protection keychain. Without the profile, `build.sh` refuses: the seal key would go into the login keychain, which releases don't trust, so the next release would ask for the backup folder again. It prints where Xcode keeps a copy, if it has one.
- **The self-signed "Kept Dev" certificate** keeps the signature stable for your own builds. Without a profile, the seal key lives in the login keychain. A certificate with no Team ID may be refused the Photos permission without macOS asking. Kept reads the library only with that permission, so if your build is refused, sign it with a Developer ID.
- **Ad-hoc signing** changes with every build, so access has to be granted again each time. Fine for CI, painful otherwise.

Switching between identities resets Kept's permissions and the seal once.

Only the maintainer can produce releases. Notarizing needs the Developer ID, its provisioning profile, and the notarization credentials. See [RELEASING.md](RELEASING.md).

## Writing text people see

Kept's copy is short, plain, and says the outcome first:

- Say what's true and what to do. Give the reason only when someone needs it to decide.
- Titles of six words or fewer, a subtitle of one clause, a caption of one sentence, an alert of two sentences, three if data is at risk.
- Full stops, not dashes. A single status phrase takes no full stop.
- Paths, exit codes, and tool names go in the log, never the interface.
- One name per thing: **backup folder** (not destination or mirror), **backup** (not run or export), **stop** (dialogs keep Cancel), **connected** (not mounted), **copying** (not exporting), **backup index** (not export database).

## Pull requests

Run the tests first, in Xcode or with `swift test`, and `./build.sh --no-install` if you touched the bundle or the scripts. CI runs all three on `macos-26`, Kept's minimum. Keep comments in the house style: say why the code is the way it is, including what went wrong before.
