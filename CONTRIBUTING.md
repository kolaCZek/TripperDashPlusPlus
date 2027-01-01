# Contributing to TripperDash++

Thanks for your interest! This project is small but ambitious, and **any kind of help is welcome** — from a single tested-bike confirmation to a full feature PR.

## Quick contribution paths

### 🏍️ I have a non-Guerrilla Royal Enfield with a Tripper Dash

This is the **most valuable** contribution right now. The Guerrilla 450, Himalayan 450/750 and Bear 650 are confirmed; reports for other bikes, model years and firmware versions are what's still missing before we can claim broader compatibility.

1. Try [better-dash](https://github.com/kolaCZek/better-dash) (Python reference impl) against your bike.
2. If the handshake completes and you see frames on the dash, [open an issue](../../issues/new?template=tested-bike.md) with:
   - Bike model + year
   - Tripper firmware version (visible in the RE app, About section)
   - iOS version of phone used for the original RE app pairing
   - Any quirks (different SSID prefix, different default password, etc.)

### 🐛 I found a bug

[Open an issue](../../issues/new?template=bug-report.md) with:
- iPhone model + iOS version
- Bike model + Tripper firmware
- Steps to reproduce
- Expected vs actual behavior
- App version from Settings → About (`version · commit`)
- Logs, if you can — Console.app on a Mac (subsystem `eu.kolaczek.tripperdashpp`); in a Debug or TestFlight build also Settings → Export log (App Store builds don't have it; it covers the last hours of riding, also before a restart or a crash, since the last log you sent)

### 💡 I have a feature idea

[Open an issue](../../issues/new?template=feature-request.md). Please skim the open issues first so you can 👍 an existing one instead of opening a duplicate.

### 🔧 I want to write code

Awesome. Please:
1. **Open an issue first** before starting work on anything non-trivial — there might be design decisions worth discussing, or it might already be in progress.
2. Fork, branch from `main`, do the work, open a PR.
3. PR title format: imperative present, short and specific (e.g. `Add RSA session-key exchange`, `Fix initial-burst seg_count`).
4. CI must pass — the `fake_dash` pytest suite + Docker image build (on PRs touching `tools/` or `TripperDashPP/`), plus an `xcodebuild test` of the app and its Swift unit-test target on macOS (except on website-, docs- and Markdown-only PRs). The macOS build doesn't run on a draft: it starts when you mark the PR ready for review. But remember: **fake_dash is a permissive plumbing harness, not a protocol authority.** Anything touching the K1G wire format must also be byte-verified against [better-dash](https://github.com/kolaCZek/better-dash).
5. New Swift code should follow Apple's [Swift API Design Guidelines](https://swift.org/documentation/api-design-guidelines/).

## Development setup

See [README.md → Building](README.md#building). TL;DR:
- Xcode 27+ and a macOS that runs it
- Paid Apple Developer Program membership (the Hotspot Configuration entitlement can't be signed by a free Personal Team)
- No API keys needed — OSM tiles and MapKit need none; Google mode needs a `TripperDashPP/Secrets.xcconfig` (see `Secrets.xcconfig.example`), without it the app runs Apple-only
- Real iPhone — the Simulator can't open Wi-Fi to the bike
- Optional: Docker, to run the `fake_dash` harness (`make fake-dash-up`); Python 3.11+ and `pip install -e "tools/fake_dash[dev]"` to run its tests (`make fake-dash-test`)

## Project conventions

- **Code & file paths**: English.
- **User-facing strings in the app**: English (no `.strings` catalog yet). Spoken voice prompts are localized in code (`VoicePhrase`).
- **README, docs, PR/issue text**: English (so the global RE community can read it).
- **Internal discussion** (Discord, my own notes): whatever language is natural — but the result that ends up in the repo is English.
- **Commit messages**: imperative present (`Add K1G handshake`, not `Added` / `Adds`). Reference issue numbers when relevant.

## Code of conduct

Be excellent to each other. This is a hobby project; nobody is paid to be here, including me. Constructive criticism welcome, snark not. If something feels off, [reach out privately](https://github.com/kolaCZek) instead of escalating publicly.

## License of contributions

The project is released under the [PolyForm Noncommercial License](LICENSE), but that license alone would stop even *me* from shipping the official app commercially (the App Store build, paid or not, is a commercial distribution). So contributions need a small extra grant:

**By submitting a PR you agree that:**

1. Your contribution is licensed to everyone under the same **PolyForm Noncommercial** terms as the rest of the project; **and**
2. You additionally grant **Martin Kolací (@kolaCZek)** a perpetual, worldwide, royalty-free license to use your contribution **without the noncommercial restriction** — so the official TripperDash++ can be published on the App Store and dual-licensed if needed.

In plain terms: everyone keeps the code free for noncommercial use, and only the original author can distribute it commercially. If you contribute substantial code I may ask you to add yourself to a future `CONTRIBUTORS.md`.

## Questions?

Open a [discussion](../../discussions) (once enabled) or DM me on GitHub.
