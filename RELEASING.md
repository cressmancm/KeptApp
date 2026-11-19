# Releasing Kept

Releases are notarized Developer ID builds, published as GitHub releases. Only the maintainer can make one. They come from `release.sh`, not from Xcode's Archive: the Xcode project is for working on Kept.

## Once

- A **Developer ID Application** certificate in the keychain: Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application.
- Its **provisioning profile**, saved as `app/Kept.provisionprofile`: developer.apple.com → Profiles → + → Developer ID, for the App ID `com.chipcressman.Kept`. The portal names the download after the profile, so rename it. It's gitignored, so it can go missing from a checkout; Xcode keeps a copy named "Kept Default Profile" in `~/Library/Developer/Xcode/UserData/Provisioning Profiles/`. Without it, `release.sh` refuses, because the seal key would stay in the login keychain. So does `build.sh`, because a build installed without it makes the next release ask for the backup folder again.
- **Notarization credentials** under the keychain profile `kept-notary`:

  ```bash
  xcrun notarytool store-credentials "kept-notary" --apple-id YOUR_APPLE_ID --team-id YOUR_TEAM_ID
  ```

## Each release

1. **Bump the version** in `app/Info.plist`: `CFBundleShortVersionString` (`1.2`) and `CFBundleVersion` (one more than last time). Edit the two values by hand. `PlistBuddy -c Set` rewrites the whole file and drops its comments.
2. **Point the README** at the new zip: the Download section names `Kept-<version>.zip`.
3. **Commit** as `Kept <version>`, push, and wait for both CI jobs to pass.
4. **Build:** `cd app && ./release.sh`. It checks the certificate and the notary profile first, then builds with the secure timestamp and without the review tools, checks the app's Python packages against the lock, submits for notarization (usually a few minutes), staples the ticket, and runs a Gatekeeper check. Then it unzips the zip as a download would be, and checks the signature and Gatekeeper on that copy too: a zip that unpacks broken fails here, not for the people who download it. The first time, codesign asks for the Developer ID key; choose Always Allow, or it asks for each of ~200 files. You get `app/dist/Kept-<version>.zip` and its SHA-256. If notarization is rejected, the script prints Apple's log, which names every file and why.
5. **Install it yourself** from the zip: quit Kept, replace `/Applications/Kept.app`, open it, check the version in Settings → Advanced, and run Test Library Access.
6. **Try it as a new user would**, in a macOS account that has never run Kept: System Settings → Users & Groups → Add User. Your own account already has Kept's settings, its keychain item and its permissions, so it can't show what a first install is like.
   - AirDrop the zip to that account, so it arrives quarantined, as a download does.
   - Open it, move Kept to Applications when asked, and go through setup: Photos access (Allow Full Access), notifications, and a backup folder on an empty disk or a new folder, allowing the drive when macOS asks.
   - Back Up Now, and check that it finishes and the folder fills with dated folders.
   - Delete the account afterwards. It holds a copy of the library's photos.
7. **Tag** the commit it was built from, and push the tag:

   ```bash
   git tag -a v<version> <commit> -m "Kept <version>"
   git push origin v<version>
   ```

   The tag must be plain, `v1.2` or `v1.2.3`. Kept's update check only recognises that form. Anything else, such as `v1.2-beta`, is ignored.
8. **Publish:**

   ```bash
   gh release create v<version> app/dist/Kept-<version>.zip --title "Kept <version>" --notes-file notes.md --latest
   ```

   Then download the zip from the release and check its SHA-256 matches. A beta goes out with `--prerelease` instead, which GitHub's "latest", and so Kept's update check, leaves out.

## Release notes

Follow the earlier releases:

- One sentence on what the release is for.
- **Install:** download, open, follow setup.
- **Updating:** anything people coming from older versions need to know. Say it whenever setup runs again, as it did from 1.0 to 1.1.
- **What's new:** outcomes, in the app's voice (see CONTRIBUTING.md).
- **Requirements:** macOS 26 or later, Apple silicon, room for the library.
- **Checksum:** the zip's SHA-256.

## The Mac App Store

Not released yet. The plan is to submit the store version first, and keep the direct download until Apple approves it.

Once: an Apple Distribution certificate, a Mac Installer Distribution certificate, and a Mac App Store Connect provisioning profile for `com.chipcressman.Kept`, saved as `app/KeptAppStore.provisionprofile`.

```bash
cd app
./package-app-store.sh    # leaves dist/Kept-<version>-app-store.pkg, and uploads nothing
```

Upload the package with the Transporter app, and try it through TestFlight before sending it to review. Don't open the package on a Mac that runs the direct download unless you mean to switch: it installs over Kept in Applications, and the first launch moves the backup index into the sandbox container.

Still to check on a TestFlight build: a backup that runs to the end (the move to `Removed from Photos`), a scheduled backup, the reconnect to a share, and the state carried over from the direct download.

## After

From 1.2 on, Kept checks GitHub once a day, so people see the new version in the menubar within a day. Copies older than 1.2 don't check, and reach the release only through the README and GitHub.
