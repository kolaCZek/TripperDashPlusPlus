# Versioning & releases

**Semantic versioning: `MAJOR.MINOR.PATCH`** (e.g. `1.0.1`). Always three numbers.

- **PATCH** (`1.0.0` → `1.0.1`) — small fixes, cosmetics, bug fixes, tweaks. Nothing new for the user, it just works better (e.g. speed-camera marker cleanup, along-route alert fix).
- **MINOR** (`1.0.x` → `1.1.0`) — a new, backward-compatible feature the user gains (new alert type, new screen, another voice language).
- **MAJOR** (`1.x` → `2.0.0`) — big rework / breaking change of behaviour. Rare.

**A merge to `main` does NOT imply a new release.** `main` accumulates merged work; a version is *cut* deliberately when we decide the accumulated changes are worth shipping. Several PRs can land on `main` under the same unreleased version, then one release bundles them.

**Two iOS version numbers (don't confuse them):**
1. **Marketing Version** (`CFBundleShortVersionString`) = the semver above, e.g. `1.0.1` — what testers/users see. Bumped per semver only when cutting a release.
2. **Build number** (`CFBundleVersion`) = an integer that must be **unique within a given marketing version** (Apple only requires uniqueness per `CFBundleShortVersionString`, NOT globally). **Strategy: reset the build number to `1` whenever the marketing version changes**, then increment it for each additional upload of that same version. So `1.0` → build 1; `1.0.1` → build 1 again (fresh version); a second 1.0.1 upload → build 2, a third → build 3. This mirrors how big apps ship (e.g. Waze `5.22.0 (1)`), and `1.0.1 (3)` then unambiguously reads as "the 3rd build of 1.0.1". (Historical note: `1.0.1` first shipped as build 2 before we adopted this reset convention — harmless, just not reset. From the next version onward, reset to 1.)

**Release procedure (when cutting a version):**
1. Merge the intended PR(s) into `main`.
2. For a new MINOR or MAJOR version, rewrite `WhatsNewView`'s items and bump `WhatsNew.version` (`UI/StreamingView.swift`); `test_whats_new.py` fails until they match the Marketing Version.
   In Xcode: set **Marketing Version** per semver, and set the **build number** — reset to `1` for a new marketing version, or increment it if re-uploading the same version.
3. Archive → Distribute → App Store Connect → Upload.
4. Processing done → **internal testers** get it immediately (no review) — verify on-device.
5. Promote to the **external group** (Beta Riders) for wider testing.
6. Tag the release in git: `vMAJOR.MINOR.PATCH` (e.g. `v1.0.1`) + a GitHub release.

**TestFlight review rules:**
- **Internal testing** — never reviewed; every build is available right after processing. Iterate here.
- **External testing** — beta review (~1 day) mainly on a **new marketing version** or a significant feature/permission/compliance change. A new *build* of the same version usually auto-approves without review.
- **App Store (public) release** — full App Review every time (~1–2 days, stricter). Only relevant once we ship publicly beyond beta.
