# Cosmo Media Player Pro – Mac

A macOS port of [Cosmo Media Player Pro – App Edition](../CosmoMediaPlayerPro-App) from [cosmolabs-kr/Wallpaper](https://github.com/cosmolabs-kr/Wallpaper). Same wallpaper, same settings panel: it sits beneath the desktop icons, with working media buttons, a live spectrum of what your Mac is playing, and synced lyrics.

Requires **macOS 14.2 or later** (Apple silicon or Intel).

## Install

1. Download `CosmoMediaPlayerPro-Mac.zip` from the [latest release](https://github.com/simingf/Wallpaper/releases/latest) and unzip it. Move **Cosmo Media Player Pro.app** to Applications.
2. The app is not notarised. The first time, right-click it → **Open**. If macOS says it is damaged or will not open it, run this once and try again:

   ```bash
   xattr -dr com.apple.quarantine "/Applications/Cosmo Media Player Pro.app"
   ```

3. Start it. Nothing opens: the desktop changes, and a Cosmo icon appears in the menu bar (**Pause Behind Windows**, **Start at Login**, **Quit Cosmo**).

   *Start at Login* remembers the app where it is when you tick it: move it to Applications first. macOS may ask you to allow it in System Settings → General → Login Items (the menu then shows a dash and opens that page). After a rebuild or an update, untick and tick it again.

Or build it yourself (needs the Xcode command line tools: `xcode-select --install`):

```bash
CosmoMediaPlayerPro-Mac/build.sh && open CosmoMediaPlayerPro-Mac/build
```

## Permissions

macOS asks for two, once each:

- **System Audio Recording** – for the spectrum. The audio is analysed in memory only. Without it the analyzer stays flat. (System Settings → Privacy & Security → Screen & System Audio Recording.)
- **Automation → Music / Spotify** – to read the current track and send play / pause / next / previous. Asked the first time each player is running. (Privacy & Security → Automation.)

A self-built or newly updated copy can be asked again: the app is signed ad hoc, so macOS treats each build as a new app.

## How it differs from the Windows edition

- **Players:** Music and Spotify. macOS has no public "now playing" interface for other apps, so the app asks these two players directly. Browsers and other players are not shown; their sound still drives the spectrum.
- **Pausing:** instead of upstream's pause rules, one switch in the menu bar: **Pause Behind Windows** (on by default). While it is on and 90 % or more of the wallpaper is behind windows – or none of it shows, with a full-screen app or the screen locked – it holds a still picture, and drawing, audio analysis and track updates stop (about 1 % of a CPU core on an M4 Max instead of about 41 %). It checks five times a second, and at once when an app is activated, hidden or quit, the Space changes or a mouse button is released; it is live again about 20 ms after that. Switched off, it keeps moving behind windows (about 41 % of a core) and pauses only while none of it shows.
  Window managers that move windows aside without macOS noticing (AeroSpace switches workspaces that way) can wake it at once: they run `/usr/bin/notifyutil -p io.github.cosmoplayer.mac.windows-changed` after each change. For AeroSpace, in `aerospace.toml`:

  ```toml
  exec-on-workspace-change = ['/usr/bin/notifyutil', '-p', 'io.github.cosmoplayer.mac.windows-changed']
  ```
- **Defaults:** *Hide when nothing plays* is on and the clock is 12-hour; that is what *Reset everything* returns to. These are set in [`defaults.txt`](defaults.txt), which the build writes into its copy of the page.
- **Battery:** on battery or in Low Power Mode it draws at most 30 frames a second.
- **Several displays:** with *All displays*, the scene is drawn at the pixel density of the display the player is on, not at the Retina density of a laptop beside it.
- **Updates:** no self-update. When the original publishes a newer version, the settings panel's update button opens this fork's release page (new versions are built here automatically, usually within a day).
- **Clicks:** a player button wins over a desktop icon that overlaps it (on Windows the icon wins).
- **All displays** (Settings → General → *Wallpaper on*) only spans displays when *Displays have separate Spaces* is off (System Settings → Desktop & Dock). *This display* works either way.
- Start options: `--window` (an ordinary window), `--debug` (Safari's Web Inspector can attach).
- Settings are kept in the app's web storage; the picked background picture in `~/Library/Application Support/CosmoPlayer`. Log: `log stream --predicate 'subsystem == "io.github.cosmoplayer.mac"'`.

## How the port is built (and stays in step)

The wallpaper itself is upstream's web UI, `CosmoMediaPlayerPro-App/web`, **used unchanged** – the build copies it into the app. Only the Windows host program (`CosmoPlayer.exe`, C#) is replaced, by a small native Swift program here that speaks the same message protocol:

| Upstream (Windows) | Here (macOS) |
| --- | --- |
| WebView2 + `window.chrome.webview` | WKWebView + [`Resources/shim.js`](Resources/shim.js), which provides the same `window.chrome.webview` before upstream's `bridge.js` runs |
| `MediaBridge.cs` (Windows media session) | [`NowPlaying.swift`](Sources/NowPlaying.swift): Music / Spotify over AppleScript, driven by their change notifications |
| `AudioBridge.cs` (WASAPI loopback, NAudio FFT) | [`AudioTap.swift`](Sources/AudioTap.swift): Core Audio process tap, Accelerate FFT, same 64 bands |
| `Program.cs` (window, page, messages) | [`Host.swift`](Sources/Host.swift), with [`SchemeHandler.swift`](Sources/SchemeHandler.swift) serving the page |
| `DesktopLayer.cs`, `DesktopInput.cs` | [`Host.swift`](Sources/Host.swift) (window at the desktop level), [`DesktopInput.swift`](Sources/DesktopInput.swift) (pointer reports; a transparent window above the icons takes presses on the player's controls only) |
| `SpanPlayback.cs` pause rules, tray icon | [`Visibility.swift`](Sources/Visibility.swift): window occlusion plus a check of how much other windows cover (five times a second, and on window-changing events); [`Power.swift`](Sources/Power.swift): the battery frame cap; [`StatusMenu.swift`](Sources/StatusMenu.swift): the menu bar icon |

No Electron, no bundled browser, no local server: it uses the system's WebKit. Beyond drawing the page, its own work is the spectrum while sound plays, a track-position check every 3 s while a track plays, and reacting when a player announces a change or the pointer is over the player's controls.

The port only **adds** files (this folder and `.github/`); no upstream file is edited. So upstream changes merge without conflicts, and a new upstream version needs no Mac-side work unless upstream changes the host protocol:

- [`sync-upstream.sh`](sync-upstream.sh) merges upstream, then runs [`check-upstream.sh`](check-upstream.sh), [`build.sh`](build.sh) and [`smoke-test.sh`](smoke-test.sh).
- `check-upstream.sh` reads every message upstream's Windows host sends or accepts and compares them with [`contract.txt`](contract.txt). A new one fails the build with its name, so it cannot slip through unnoticed.
- `smoke-test.sh` loads the page in the built app and fails on any script error.
- GitHub Actions: [`sync-upstream.yml`](../.github/workflows/sync-upstream.yml) does this daily and pushes to `main` when all of it passes, or opens an issue when it does not; [`mac.yml`](../.github/workflows/mac.yml) builds every push and publishes each new upstream version as a release; later pushes replace that release's zip, so it always matches `main`. The version number comes from upstream's `CosmoPlayer.csproj`.

By hand:

```bash
CosmoMediaPlayerPro-Mac/sync-upstream.sh && git push
```

## Credits

Everything visible is the work of CosmoLoop and the upstream contributors; see the [upstream README](../CosmoMediaPlayerPro-App/README.md), including the notes on the [character illustration](../CosmoMediaPlayerPro-App/README.md#character-illustration), which apply here unchanged.
