# Publishing Hancho

`make beta` and the mise release commands run [macos-release](https://github.com/gabriel/macos-release)
under this checkout’s build lock. The tool is pinned by commit and SHA-256 in
`mise.toml`. Pin the [Mac mini workflow](../.github/workflows/ci.yml) to the
same commit. Update these together, then run `mise install`, `mise check` and
`mise test-release`.
`release.toml` selects the signed feed workflow, build commands, installer art,
signing identity, Sparkle account and publication destinations.

Use the Apple silicon release Mac and a clean checkout of the reviewed commit
at the tip of `origin/main`. Run `HANCHO_SWIFT_PM=xcode mise setup` to put the
pinned Sparkle tools in Xcode's `SourcePackages` for manual commands. The
one-command beta runs this setup itself.
Ordinary debug and optimized builds omit the update feed. Only distribution
builds add the trusted public key and `https://hancho.app/appcast.xml`.

## Release Mac

- Install Xcode, mise, librsvg (for `rsvg-convert`) and GitHub CLI. Use the
  Apple Developer ID Application identity for team `U2622K69A6`. For a separate
  unlocked signing keychain, set `HANCHO_SIGNING_KEYCHAIN` to its absolute path.
- Use a Keychain profile for Apple notarization. The default name is `REL`.
  `HANCHO_NOTARY_PROFILE` selects another stored profile.
- The existing Sparkle Ed25519 key belongs to Keychain account `hancho`.
  The release task checks its public half against `public_key` in
  `release.toml`. If it is missing, unlock or restore the original
  Keychain entry. A new key would strand existing installations.
- Sign in to GitHub CLI with release access to `gabriel/hancho`. Sign in to
  Wrangler with access to the `hancho` Worker, the private `hancho-updates`
  bucket and the hancho.app domain. Keep all credentials outside the checkout.

## Unattended signing on the Mac mini

The release account uses Fritz’s dedicated keychain. It holds the team’s
Developer ID identity and Apple notarization profile alongside **separate**
Sparkle accounts for Hancho and Fritz. After `HANCHO_SWIFT_PM=xcode mise setup`,
run `mise check-release-credentials` to check Apple’s service, verify a test
signature against Hancho’s shipped public key and sign a disposable executable.
This works over SSH without unlocking the login Keychain. It does not create
or publish a release.

For a new release Mac, provision the Apple identity and profile following
[Fritz’s unattended setup](https://github.com/gabriel/fritz/blob/954d85d3fa5b7445616eef3125752776774e2973/docs/agents/releases.md#unattended-releases-on-macos).
Keep the owner-only directory and its unlock file protected as signing material.
Use the existing Hancho Sparkle export. If the only copy is in the login
Keychain, run the pinned `generate_keys --account hancho -x` once from the
unlocked desktop session, targeting a private temporary file. Approve that
transfer on the release Mac. Never generate a new key or use the Fritz account.

From the Hancho checkout, import the export once and delete the temporary
copy. The helper refuses to overwrite an existing entry. Skip the import
when Hancho is already provisioned.

```sh
release_dir="$HOME/Library/Application Support/Fritz Release"
mise exec -- macos-release keychain import-sparkle "$release_dir" hancho < /secure/path/to/hancho-export
```

Enable automatic selection only after the checks pass.

```sh
HANCHO_RELEASE_CREDENTIALS_DIR="$release_dir" mise check-release-credentials &&
  touch "$release_dir/hancho-enabled"
mise check-release-credentials
```

For a custom directory set `HANCHO_RELEASE_CREDENTIALS_DIR` to its absolute
path for every task. The dedicated setting takes precedence over
`HANCHO_SIGNING_KEYCHAIN` and applies to app and DMG signing, notarization,
and Sparkle feed generation and verification. The release tasks use the
pinned macos-release unlock helper and pipe the Hancho key to Sparkle over standard input.
Without the override or Hancho marker, the original interactive setup applies.
GitHub and Cloudflare authorization remain separate.

## Beta libraries

Every new beta build resolves the GitHub dependencies in a temporary copy
under `dist/`. Revision pins use the remote default branch tip, including
Fritz, Swift Component Catalog, Model Catalog, Forms UI and llama.cpp.
Versioned Swift packages use the highest stable `X.Y.Z` or `vX.Y.Z` tag.
Cargo selects the newest compatible crates.io versions within the declared
requirements and Rust version. The release tools and compiler stay pinned.

The build adjusts the temporary Fritz and component manifests to share
the same dependencies across Swift and Rust. It verifies the resolved Git
commits, then compiles with locked dependencies. Just before signing, it
checks every GitHub library again, including the full commit behind each
stable tag. If a dependency changed during compilation, the beta build
discards that attempt, resolves fresh dependencies and rebuilds once.
A second change, failed lookup, incompatible resolution or build error
stops the beta. Ordinary builds, CI and stable releases keep their
checked-in pins.

Run `mise build-beta` for a local optimized, ad hoc signed build without
publishing. The build summary in `dist/Hancho.app/Contents/Resources/Libraries.txt`
lists resolved GitHub libraries (including test dependencies SwiftPM resolves),
commit dates in UTC, titles and direct crates.io versions.

The **Out of date** column compares each GitHub library with the same upstream
target used for beta builds. It shows a newer stable version or the first 12
characters of the default branch tip if it differs from the pinned commit.
For a changed tip, the **Latest** line immediately below the built commit
shows the upstream commit’s UTC date and title. If that lookup fails, the
short hash stays visible. A blank cell means the pin is current. `unknown`
means Git could not determine the latest version or commit. These checks run
in parallel and never change the pins or require a connection to finish an
ordinary build.

For distribution betas, `dist/releases/<version>/work/` also keeps `Package.resolved`,
`Cargo.lock` and `pins.json` for the local Git checkouts. A release tag alone
doesn't identify the beta dependencies. Resuming notarization reuses the
prepared app and its report. A fresh build resolves GitHub again.

## Publish the next beta

On the configured release Mac, run either `make beta` or

```sh
mise run beta
```

With no arguments this **publishes immediately** after verification. It checks
signing credentials, GitHub access and the R2 bucket, then prepares and verifies
the installer, creates a GitHub prerelease, updates the signed Sparkle feed and
checks the public download at [hancho.app/download/beta](https://hancho.app/download/beta).
After uploading the feed, the publisher deploys the Worker and static assets
from the same commit. This includes the automatic beta after CI passes on
`main`. Set `HANCHO_DEPLOY_SITE=0` to skip the site for a one-off beta.

On the [signing host](https://github.com/gabriel/macos-release/blob/7b20a23b48137dcc1a704c0652236e52a52511d8/docs/host-beta.md#recovery)
with `recover_beta` enabled, a new commit on main during notarization skips
publication and leaves the build number reserved. The next green commit
can publish. GitHub timeouts trigger bounded retries. If those run out, the
next authorized request checks for a draft or tag and finishes any partial
publication from the verified artifacts before advancing the checkout.
Keep `dist/releases/` intact. Conflicting artifacts still require inspection.

Hancho and Fritz share the macos-release version selector.
It starts from the version in `Cargo.toml`, increments `-beta.N`, and moves to
the next patch after a stable release. Both the signed feed and local
`dist/releases/*/work/source.json` records reserve versions and build numbers.
If GitHub has a release missing from the feed, finish or reconcile that
publication first. Hancho cannot infer its build number from the tag alone.

Optionally commit `docs/releases/<version>.md` for custom notes. Otherwise
the command saves installation instructions and a link to the changes since
the last build in `dist/releases/<version>/work/notes.md`. Source files stay
unchanged.

For an interrupted run, use the version and build printed at the start.
Resume preparation with `mise beta VERSION BUILD` if needed, then run
`mise publish VERSION BUILD` from the same checkout. Running `mise beta`
without arguments again selects a new version. If the feed already includes
the build, check the live download before taking further action.

## Prepare and inspect manually

Commit release notes at `docs/releases/<version>.md`. Use a unique version
and a build number greater than every previous build across both channels.
Build 1 is reserved for source builds. A beta version ends in `-beta.N`.

With both arguments, `mise beta` stops after verification. For example, to
inspect the second beta before publishing it, run the two commands separately.

```sh
mise beta 0.1.0-beta.2 3
mise publish 0.1.0-beta.2 3
```

For a later stable release, use a new build number and stable version.

```sh
mise release 0.1.0 4
mise publish 0.1.0 4
```

Run the prepare command first. It signs the nested Sparkle helpers and the app
with the hardened runtime, submits the app and disk image separately to Apple,
staples the tickets, mounts the disk image read-only and checks Gatekeeper,
the app identity, version, update configuration and architecture. It produces
the DMG, `SHA256SUMS.txt` and signed `appcast.xml` under
`dist/releases/<version>/`. Inspect these before publishing. If notarization is
interrupted, rerun the same prepare command from the same commit. Submission
IDs are retained in the version’s `work/` folder.

## Publish

The publish command repeats verification, creates the GitHub release with the
DMG and checksum, compares the GitHub asset digests, and checks the R2 copy
before publishing the feed. Beta versions are GitHub prereleases. When publishing
a prepared build manually, use `HANCHO_DEPLOY_SITE=1 mise publish VERSION BUILD`
to include the website. To deploy just the site, use the
[website commands](development.md#website).

Sparkle’s Release channel sees only untagged items. Beta allows both untagged
items and items tagged `beta`. The feed is signed and bound to
`dev.fritz.Hancho`. Sparkle checks the archive signature before extraction.
Keep old versioned images available. Never replace a published disk image.

- `/appcast.xml` serves the signed feed without caching or modification.
- `/download/beta` and `/download/release` select the newest disk image of
  that kind, returning 404 when the requested channel is empty.
- `/download` prefers the latest stable release and uses the beta until the
  first stable release. Change the homepage’s beta label and links when the
  first stable version ships.
- `/updates/Hancho-<version>.dmg` supports full downloads and byte ranges.
  The bucket has no public directory listing or write route.

The publish command compares the live feed and full public download with the
verified local files. If deployment is interrupted after uploading the feed,
check the signed feed and the existing GitHub release before retrying. Deploy
the matching site separately if needed. Never revert a feed to an older build.
