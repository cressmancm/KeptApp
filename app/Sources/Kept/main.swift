import AppKit
import Foundation

// Under Xcode's tests the app is the test host: XCTest loads the test bundle
// into it once it has finished launching. Nothing of Kept's own may start then.
// Claiming the single instance would quit the Kept you use, and the scheduler
// would run real backups. So the host only runs an empty application.
if Config.isTestHost {
    MainActor.assumeIsolated { NSApplication.shared.run() }
    exit(0)
}

// Kept has four modes, chosen before any UI exists.
//
// `--staleness-check` is the LaunchAgent's headless invocation: it reads the
// run history, may post a notification, and exits — it must never become the
// menubar app, or the watchdog would resurrect an app the user deliberately
// quit. That decision has to happen ahead of SwiftUI, which is why this file
// exists and `KeptApp` no longer carries @main.
if CommandLine.arguments.contains("--staleness-check") {
    // The App Store flavor, started by the job the direct download left
    // behind: its own job runs the check, so this one does nothing, or the
    // warning would be posted twice. launchd names the job that started a
    // process in XPC_SERVICE_NAME.
    if Distribution.isAppStore,
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"]
            == StalenessAgent.directDownloadLabel
    {
        exit(0)
    }
    StalenessCheck.runAndExit()
}

// `--hold-removed <file>` is osxphotos' cleanup command, run once per file the
// mirror would delete. Same rule: no UI, do the one thing, exit.
if CommandLine.arguments.contains("--hold-removed") {
    RemovedPhotos.runHoldAndExit(arguments: CommandLine.arguments)
}

// `--expire-removed <days>` and `--remove-empty-folders` are the backup's
// cleanup, in a process the backup can kill. Same rule again.
if CommandLine.arguments.contains(RemovedPhotos.expireFlag)
    || CommandLine.arguments.contains(RemovedPhotos.removeEmptyFlag)
{
    RemovedPhotos.runMaintenanceAndExit(arguments: CommandLine.arguments)
}

// What a changed copy of Kept will be held to, read before anything else
// can change the app on disk. See AppSeal.
_ = AppSeal.runningRequirement

// Opened straight from a download, macOS runs Kept from a temporary copy whose
// path would go into the login item and the daily check. Move first, before
// this copy claims anything or quits the installed one.
//
// Not the App Store flavor: the store installs it in Applications, and the
// sandbox wouldn't let it move itself.
if !Distribution.isAppStore, AppLocation.isTranslocated {
    MainActor.assumeIsolated { AppLocation.offerMoveAndExit() }
}

// Everything past here is the menubar app, and there must only be one.
SingleInstance.claim()

// Kept's first identifier was com.chip.Kept. Carried over once, after any copy
// still running under it has quit and before anything reads a preference.
// The App Store flavor never ran under that identifier, and the sandbox
// refuses the launchctl and tccutil the cleanup uses.
if !Distribution.isAppStore { IdentityMigration.runIfNeeded() }

KeptApp.main()
