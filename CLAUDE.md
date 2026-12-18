# CLAUDE.md

This repo is a fork of [cosmolabs-kr/Wallpaper](https://github.com/cosmolabs-kr/Wallpaper) ("upstream"). The fork's own work is the macOS port in `CosmoMediaPlayerPro-Mac/`; see its README.

## The one rule: never edit upstream's files

The fork only **adds** files: `CosmoMediaPlayerPro-Mac/`, `.github/` and this file. Everything else (`CosmoMediaPlayerPro-App/`, the root `README.md`, `PRIVACY.md`) is upstream's and must stay byte-for-byte as upstream has it, so upstream's changes always merge without conflicts.

- A change to how the page behaves on the Mac goes in the Mac host (`CosmoMediaPlayerPro-Mac/Sources/`, `Resources/shim.js`), or is applied to the app's *copy* of the page in `build.sh`. Never edit `CosmoMediaPlayerPro-App/web/` directly.
- Settings defaults that differ from upstream's go in `CosmoMediaPlayerPro-Mac/defaults.txt`; `build.sh` writes them into the copied `settings.js` and fails if an option is gone.
- Fork-specific docs go in `CosmoMediaPlayerPro-Mac/README.md`, not the root README.

## Pulling from upstream

Already automated; no manual remote setup is needed.

- `CosmoMediaPlayerPro-Mac/sync-upstream.sh` adds the `upstream` remote if missing, merges `upstream/main`, then runs `check-upstream.sh` (host protocol vs `contract.txt`), `build.sh` and `smoke-test.sh`.
- `.github/workflows/sync-upstream.yml` runs it daily and pushes to `main` when it passes, or opens an issue when it does not.

Build and test locally:

```bash
CosmoMediaPlayerPro-Mac/build.sh && CosmoMediaPlayerPro-Mac/smoke-test.sh
```
