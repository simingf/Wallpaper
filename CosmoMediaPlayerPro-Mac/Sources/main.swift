// macOS host for the Cosmo Media Player Pro wallpaper.
//
// The wallpaper itself is upstream's web UI (CosmoMediaPlayerPro-App/web), copied into the app
// bundle unchanged at build time. This program replaces upstream's Windows host, CosmoPlayer.exe:
//
//   Host.swift           the window beneath the desktop icons, the page and its messages
//   SchemeHandler.swift  serves the page and the user's files to it
//   DesktopInput.swift   the pointer, for the page's controls
//   Visibility.swift     pauses while windows cover the wallpaper
//   NowPlaying.swift     the current track, from Music or Spotify
//   AudioTap.swift       the spectrum of what the Mac plays
//   Power.swift          battery / Low Power Mode, for the frame cap
//   StatusMenu.swift     the menu bar icon
//
// Options:
//   --window   an ordinary 1280x720 window instead of the desktop wallpaper
//   --debug    allow Safari's Web Inspector (Develop menu) to attach
//   --snapshot <file.png>   load the page in a window, save a picture of it, print a few
//              checks and quit (CI uses this to see that a merged upstream page still runs)

import AppKit
import os

let log = Logger(subsystem: "io.github.cosmoplayer.mac", category: "host")

let app = NSApplication.shared
let host = Host()
app.delegate = host
app.setActivationPolicy(.accessory)
app.run()
