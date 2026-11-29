# Releasing Velox

Releases are cut by pushing a `vX.Y.Z` tag. That tag runs `.github/workflows/release.yml`, which builds, signs and publishes the release. The in-app updater (`velox update`, and the Update button in the app) installs whatever `releases/latest` points to. The weekly `version-watch.yml` job is the only automatic release path (CLAUDE.md §9). Humans cut a release only on purpose.

## Normal release

1. Check that `main` is green: `./Scripts/build.sh` and `swift run velox-selftest`.
2. Run the benchmark gate if datapath, kernel, disk or engine code changed: `docs/bench/run.sh all`. Compare the result with `docs/benchmarks.md`.
3. Bump `VELOX_VERSION` in `versions.env`, run `./Scripts/gen-versions.sh`, and commit both files as `release: vX.Y.Z — <summary>`.
4. Tag and push:

   ```bash
   git tag -a vX.Y.Z -m "vX.Y.Z — <summary>"
   ```

   ```bash
   git push origin main vX.Y.Z
   ```

5. Watch the release workflow, then check that the new release is marked **Latest** on GitHub.

## Raising the minimum macOS

An app built for a newer macOS can't launch on an older one. The updater runs inside the app, so a user who installs such an update is stuck with a dead install. Updaters before v1.13.1 don't check the minimum macOS at all, so the order of releases has to protect those users.

1. **Guard release first.** Ship a release that keeps the old minimum and contains `Updater.meetsMinimumSystem`. Every user can install it. From then on, the updater refuses any release whose `LSMinimumSystemVersion` is newer than the Mac's macOS. It records the refusal in `~/.velox/updates/<tag>/requires-macos` and shows "Velox X needs macOS N". **v1.13.1 is that release:** it was tagged from `2100238` on `release/v1.13.1` and merged back into `main`.
2. **Then the raise.** Tag `main` as usual. `Scripts/check-min-os-order.sh` runs in `release.yml` and before `version-watch.yml` tags. It fails the release unless the previous tag in `main`'s history already contains the guard. This is why the guard branch is merged into `main`.
3. **Leave time between the two releases.** The updater only reads `releases/latest`, so a user who goes straight from a pre-guard build to the raise skips the guard and is stranded. Wait until most users have had a chance to update.

When a later raise comes along (for example to macOS 28), the guard already exists, so the gate passes and you just tag. Step 3 still applies.

## If a release is bad

Use `.github/workflows/rollback.yml`. It restores a previous tag's pins, bumps the version and re-releases, because the updater only moves up. It also deny-lists the bad upstream versions in `versions.env` so version-watch doesn't pick them up again.
