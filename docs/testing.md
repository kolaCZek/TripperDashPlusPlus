# Testing

## fake_dash

`tools/fake_dash/` is a Dockerized Python emulator of the Tripper TFT. It speaks the K1G control plane on UDP/2000 (RSA handshake, ACKs, joystick events) and accepts RTP H.264 on UDP/5000 (FU-A reassembly, Annex-B dump). Run it on any laptop instead of going outside to the bike for every iteration.

**Daily use:**

```sh
make fake-dash-up         # docker compose up -d  (listens on :2000, :5000)
make fake-dash-logs       # tail container output
make fake-dash-btn-click  # send a joystick CLICK to the iPhone
make fake-dash-down       # stop
```

**Captured H.264 streams** land in `tools/fake_dash/captures/dash_capture_<ts>.h264` (gitignored). Open them with `ffplay`, `vlc`, or `mpv` to verify the encoder output. The RSA keypair the harness uses is persisted in `tools/fake_dash/keys/bike_rsa.pem` so the dash identity stays stable across restarts.

**The harness is the plumbing regression net for everything in `TripperDashPP/Tripper/` and `TripperDashPP/Stream/`.** It is intentionally permissive — it will accept packets the real dash rejects. **It is NOT authority on the wire format.** Byte-level protocol correctness is verified against `better-dash` (see the `royal-enfield-tripper-dash` skill's `scripts/verify_initial_burst.py` workflow). When adding Swift code that touches the wire format, add a matching Python test that drives `fake_dash`, but also byte-compare against the better-dash reference.

**CI:** the fake_dash Python tests (`.github/workflows/fake_dash.yml`) on PRs and pushes to `main` that touch `tools/` or `TripperDashPP/` (the suite includes Swift-source drift guards), and an `xcodebuild test` of the app + Swift unit-test target on a macOS runner (`.github/workflows/ios-build.yml`) on PRs that are not drafts and on pushes to `main`, `release/**` and tags, except website-, docs- and Markdown-only ones. **Drafts get no macOS build** (its check reads "skipped", which is not a pass): open a PR as a draft, review and field-test it there, then mark it ready and merge once that build is green. To compile a draft earlier: `gh workflow run ios-build.yml --ref <branch>`. `.github/workflows/stale.yml` runs daily: an issue with no activity for 14 days gets a `stale` label and is closed 7 days later (PRs are left alone). The simulator's Docker image is built only when `tools/fake_dash/` changes (`fake_dash_docker.yml`).

## Test suites

- **fake_dash Python suite** (`tools/fake_dash/tests/`): K1G packet builders, RTP FU-A reassembly, RSA handshake, ETA pipeline, rolling-window tile prefetch, reroute lifecycle, maneuver catalog, roundabout parser — plus Python mirrors of pure Swift logic (GPX import/export, weather sampling, solar clock, Web Mercator, alternative-route divergence, …) and Swift-source drift guards (`tests/swift_source.py`). Run `make fake-dash-test` (on the host, after `pip install -e "tools/fake_dash[dev]"`) or `cd tools/fake_dash && pytest -v`.
- **Swift unit tests** (`TripperDashPP/TripperDashPPTests/`, Swift Testing): pure ride logic that doesn't need the bike — weather-along-route sampling/classification (incl. frost/ice/crosswind), sunset pill, ride-stats accumulation/formatting/persistence, ride history, next-waypoint ETA label, ETA TLV format, dash now-playing frames + play/pause, voice phrases + prompt scheduling, speed-camera and road-hazard announcers and speed-limit warner, route projection, saved-bikes and recent-destinations stores, saving a planned route, link-error mapping, reconnect budget, Shortcuts start/redirect policy, turn-distance text, bottom-row compass tape, 3D map camera. Run via `xcodebuild test` on a Mac (needs a concrete simulator destination); CI does this on PRs that are not drafts (`.github/workflows/ios-build.yml`).
- **Byte-verification scripts** (`scripts/` in the `royal-enfield-tripper-dash` skill): assert the Swift wire builders match `better-dash` byte-for-byte.
- **Manual on-bike tests**: the real regression net for anything touching background rendering, the projection lifecycle, or maneuver glyphs. fake_dash is blind to sequencing and rendering bugs.

When asked to add tests, **also add a fake-dash test** that exercises the same code path end-to-end — unit tests on Swift logic alone don't catch protocol mismatches.

**Simulator is mostly useless** for this app — no real Wi-Fi to the bike, no HW H.264 encoder behavior, no real CoreLocation behavior. Most testing happens on a real iPhone against either the fake-dash harness (`tools/fake_dash/`, runs on a laptop) or against the actual Tripper.
