# Strata

A Mac-assed cloud blob storage client — a native macOS client for AWS S3 and
Azure Blob Storage and services compatible with S3 (GCS later). "Transmit for blob
storage." Built AppKit-first, treating Mac platform craft as a first-class
feature, with a differentiator no competing client offers: **it tells you, before
you upload, whether your blob will actually trigger the Azure pipeline waiting for
it** (Event Grid `data.api` prediction).

> `Strata` is a working name — easy to change (bundle id `com.kizersolutions.strata`,
> matching the existing Developer ID namespace so notarization uses the same team).

## Status

**Azure Blob Storage works end to end.** Connect by picking a storage account from
a list (Azure Resource Manager), browse in a sortable List view or a Finder-style
Columns (Miller) view with a bottom path bar and an object inspector/preview, and
move bytes both ways as streaming, queued transfers: upload (File ▸ Upload… or
drag-and-drop, including folders) — each showing the Event Grid `data.api` it will
emit — and download (⌘D, double-click, or by dragging a blob out to the Finder,
where it arrives as a file promise and fetches on drop). Space Quick Looks the real
contents of a blob. Copy a blob and paste it into the Finder to download it; paste
files in to upload them. Full keyboard navigation — including Back/Forward and Go to
Folder — and it reopens the account and folder you were last in. Save places to a
Finder-style Favorites section in the sidebar, across accounts. A unit-test suite
covers the prediction/parsing/sort/naming/history/favorites logic.

**AWS S3 works too**, through the same browser: pick a profile from `~/.aws/config`
and Strata signs in with the AWS CLI (SSO, `aws login`, assume-role with or without an
MFA code, and static keys all work, since the CLI resolves them). Buckets in other regions are found automatically, and
uploads predict whether they'll emit `s3:ObjectCreated:Put` or
`:CompleteMultipartUpload`. Delete works on both clouds, and says whether the
account will keep what you delete.

**Services compatible with S3** (MinIO, R2, Backblaze and the like) connect by address,
with access keys or an AWS CLI profile.

**Objects can be managed in place.** New Folder, Rename (Return), folder downloads,
temporary links, and copies between folders, buckets and accounts by copy and paste or
by dragging. View ▸ Show Two Panes (⌘\) puts two places side by side, each in its own
account.

**Signing in doesn't need Terminal.** The CLIs still do it and keep the result, but Strata
starts them: Sign In… opens the browser and carries on by itself afterwards. An Azure
account stays with the sign-in that opened it, whatever `az` has selected since, and the
Connect sheet lists accounts from every directory `az` is signed in to.

**Or use a key, with no CLI at all.** An Azure account key, SAS or connection string, or
S3 access keys, can be pasted into the Connect sheet. Strata tries it before saving it, and
keeps the secret in the login Keychain, never in its preferences. Go ▸ Update Key… replaces
one that's been rotated, and Settings ▸ Accounts lists them all and forgets them.

See [`ROADMAP.md`](ROADMAP.md) for the backlog and [`TODO.md`](TODO.md) for the
defects and polish items from the September 2026 review.

## Design principles

- **AppKit only.** No SwiftUI. Modern Swift 6 (strict concurrency, async/await)
  wrapped around AppKit — the framework Apple's own Mac apps use.
- **Programmatic UI.** No XIBs or Storyboards. Easier to diff, refactor, and edit.
- **macOS 26+.** Latest APIs, no back-compat conditionals.
- **Non-sandboxed, Developer ID–signed + notarized** distribution (direct, not
  the App Store) — required to piggyback existing `aws`/`az` credentials.
- **One dependency.** [Sparkle](https://sparkle-project.org) installs updates, as it
  does for most Mac apps from outside the App Store. Everything else is Apple's.

See `DESIGN.md` for the full product and architecture writeup, and
[`ROADMAP.md`](ROADMAP.md) for the near-term backlog.

## Project layout

```
Strata.xcodeproj          Hand-written, file-system-synchronized (Xcode 16+):
                          drop a .swift file in Strata/ and it is picked up
                          automatically — no project-file edit needed.
Strata/
  App/                    Entry point (main.swift), AppDelegate, programmatic menu bar
  Browser/                Dual-pane browser window + content controllers
  Model/                  Provider-agnostic core: StorageProvider, StorageContainer,
                          StorageObject, Transfer, and BlobEvent (the event model)
  Providers/S3/           Amazon S3 provider (hand-rolled REST + SigV4, no SDK)
  Providers/Azure/        Azure Blob provider (hand-rolled REST), auth strategy,
                          and the event-prediction service
  Transfer/               TransferQueue actor
  Preferences/            Classic toolbar-paned settings window
  Resources/              Assets.xcassets
```

## Build & run

```sh
# Build (Debug)
xcodebuild -project Strata.xcodeproj -scheme Strata -configuration Debug build

# Or open in Xcode and hit Run
open Strata.xcodeproj
```

The first build downloads Sparkle. If `xcodebuild` stops there without a word, it's
waiting on a Keychain question it can't show (it looks for a github.com password);
add `-packageAuthorizationProvider netrc`.

A build made here is numbered 1 and never updates itself. Only released ones do.

### Signing note

This machine currently has **no code-signing identity**, so the project is
configured to build with **ad-hoc signing** (`CODE_SIGN_IDENTITY = "-"`,
non-sandboxed, hardened runtime off) — good enough to build and run locally.
Shipping requires a Developer ID certificate, then re-enabling hardened runtime
and running notarization/stapling. Those settings are called out in
`project.pbxproj` (`ENABLE_APP_SANDBOX = NO`, `ENABLE_HARDENED_RUNTIME`).

### Continuous integration

`.github/workflows/ci.yml` builds and tests every pull request and every push to
`main`. It runs on `macos-26` and must: `MACOSX_DEPLOYMENT_TARGET` is 26.0 and the
test bundle is hosted by the app, so on an older runner the app can't launch and the
tests can't run — even though the build itself would succeed.

### Releasing

`.github/workflows/release.yml` is tag-triggered on `v*`. It runs the tests, imports
a Developer ID cert, builds Release with hardened runtime (`--options=runtime`),
makes a DMG, notarizes via `notarytool --wait`, staples, signs the update feed, and
publishes a GitHub Release. The version comes from the tag — `v0.3.0` builds
`MARKETING_VERSION=0.3.0`.

Before tagging, write what's new under `## 0.3.0` in `Strata/Resources/CHANGELOG.md`.
The release won't build without it: it's what people see in the update window, in
Help ▸ What's New in Strata, and on the release page.

**Publishing a release is what sends it to everyone.** Strata reads its feed,
`appcast.xml`, from whichever release GitHub calls the latest. To withdraw a bad
release, mark the one before it as the latest, then ship a fixed version with a higher
number; Strata never goes back to an older one. The newest disk image is always at
<https://github.com/jonathankkizer/Strata/releases/latest/download/Strata.dmg>.

One-time setup, from a Mac holding the Developer ID certificate:

```sh
./scripts/setup-release-secrets.sh /path/to/DeveloperID.p12
```

That sets the seven repo secrets the workflow reads: `BUILD_CERTIFICATE_BASE64`,
`P12_PASSWORD`, `KEYCHAIN_PASSWORD`, `SIGNING_IDENTITY`, `APPLE_ID`,
`APPLE_TEAM_ID`, `APPLE_APP_PASSWORD`. The eighth, `SPARKLE_PRIVATE_KEY`, signs
updates, and comes from the Keychain of the Mac that made it:

```sh
./scripts/setup-update-key.sh
```

Every copy of Strata refuses an update that key didn't sign, so keep a copy of it in a
password manager. If it's ever lost, make another with Sparkle's `generate_keys` and
put its public half in `Info.plist`: Sparkle accepts one change of key as long as the
disk image is signed with the same Developer ID, which is why the workflow signs that
too. It's a poor second: people wait 20 days for that update, and see no notes with it.
Never change both at once.

Then:

```sh
git tag v0.1.0 && git push origin v0.1.0
```

If notarization fails with `HTTP 403 — A required agreement is missing or has
expired`, that is an unsigned Apple Developer Program agreement, not a workflow
problem: accept it at developer.apple.com and re-tag.

## The differentiator, already modeled

`Model/BlobEvent.swift` + `Providers/Azure/EventPredictionService.swift` encode the
operation → `data.api` table from the design doc:

| Upload | REST call | emitted `data.api` |
|---|---|---|
| Small blob | `Put Blob` | `PutBlob` |
| Large blob | `Put Block` ×N + `Put Block List` | `PutBlockList` |
| Server-side copy | `Copy Blob` | `CopyBlob` |
| ADLS Gen2 (DFS) | `CreateFile` + `Flush` | `FlushWithClose` |
| SFTP endpoint | — | `SftpCreate` / `SftpCommit` |

An `UploadPlan` reports `predictedEventSummary` (e.g. "emits BlobCreated with api:
PutBlockList") from data-plane access alone — this is what surfaces per-transfer in
the queue and inspector. v2 adds reading real Event Grid subscription filters when
management RBAC is present.
