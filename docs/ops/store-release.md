# Release of the Mac app

- One tag, `v<version>`, ships everything: the GitHub release, which the in-app updater and the Homebrew cask
  follow, and the Mac App Store. There is no iOS, no Android, no server and no `CHANGELOG.md`. The host has no
  Xcode: the Tests workflow is the only build before the tag.
- What goes out is what changed under `Sources/` and `Package.swift` since the last `v*` tag. The App Store can be behind:
  `https://itunes.apple.com/lookup?id=6833477318&country=fr` gives the version on sale.
- **The pull request of the release** holds the version in `Sources/Stats/Info.plist` (`CFBundleShortVersionString` and
  `CFBundleVersion`) and the notes of the App Store.
- **Notes of the GitHub release**: the message of the annotated tag, in English, which the updater shows as the
  changelog: a subject `Stats <version>`, an empty line, then one line per change, opened by a dash. They
  cover the changes since the last tag.
- **Notes of the App Store**: `whats_new` in both locales of `scripts/app-store/listing.yml`. They cover everything since
  the version on sale in the App Store, and only what the App Store build has: [app-store.md](../app-store.md) lists
  what it leaves out (process lists apart from the network, quit buttons, updater). No emoji, 4000 characters at
  most. Change no other text of the listing, except a sentence the release makes false.
- **Before the tag**, `gh variable list` shows `APP_STORE_UPLOAD` at `true`. Otherwise hold the release and tell the owner.
  Hold it too while a version sent earlier is not on sale yet.
- **After the tag**, three things are checked: the GitHub release with `Stats.dmg` and `Stats.app.zip`, the steps
  « Upload to App Store Connect » and « Submit for review » of the job « Mac App Store upload » (a skipped step is not a
  success: read its notice), then the version on sale.
- **Sent to Apple** means that the step « Submit for review » succeeded. A tag without it is not in review, and holds
  nothing. That is the case of `v1.12.4`, uploaded and never submitted: the next version replaces it in the App
  Store, with its changes in the notes.
- **A release on GitHub alone**: when nothing since the version on sale is in the App Store build, `whats_new` stays as it
  is in every locale, and the App Store job skips with a notice that says so. The release is then finished
  (`verified`) once the GitHub release is out. The next one tells the App Store everything since the version on sale.
- `whats_new` is rewritten in every locale or in none: the job fails when only some have changed.
- There is no tag for one channel alone. When the App Store job failed and GitHub was published, run the failed job
  again: it sends neither the build nor the submission twice. When the code or the notes must change, release the
  next third number.
