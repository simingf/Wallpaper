import AppKit

/// The macOS counterpart of upstream's MediaBridge.cs: reads the current track from Music or
/// Spotify and sends them play / pause / next / previous.
///
/// macOS has no public "now playing" API for other apps (and the private MediaRemote framework
/// is closed to unentitled apps since macOS 15.4), so this asks the two players directly over
/// AppleScript. It is event driven: both players announce every track and play-state change with
/// a distributed notification, so nothing is polled except a slow position re-sync while playing
/// (the page interpolates the position between updates). A player that is not running is never
/// contacted, so nothing gets launched.
final class NowPlaying {
    var paused = false { didSet { schedule() } }

    private let post: (String) -> Void
    private let queue = DispatchQueue(label: "cosmo.media", qos: .utility)
    private var timer: Timer?
    // State, touched on `queue` only.
    private var lastKey: String?, lastState = -1, lastApp = "", lastArtKey = ""
    private var playing = false

    private struct Player {
        let id: String
        let notification: String
        let script: String          // returns {state, title, artist, album, album artist, duration s, position s, artwork}
        let commands: [String: String]
    }

    private static let players = [
        Player(id: "com.spotify.client", notification: "com.spotify.client.PlaybackStateChanged", script: """
            tell application id "com.spotify.client"
              set s to player state as text
              if s is "stopped" then return {s}
              set t to current track
              return {s, name of t, artist of t, album of t, album artist of t, (duration of t) / 1000, player position, artwork url of t}
            end tell
            """, commands: ["playpause": "playpause", "next": "next track", "prev": "previous track"]),
        Player(id: "com.apple.Music", notification: "com.apple.Music.playerInfo", script: """
            tell application id "com.apple.Music"
              set s to player state as text
              if s is "stopped" then return {s}
              set t to current track
              return {s, name of t, artist of t, album of t, album artist of t, duration of t, player position, ""}
            end tell
            """, commands: ["playpause": "playpause", "next": "next track", "prev": "previous track"]),
    ]

    private static let musicArtwork = """
        tell application id "com.apple.Music" to get raw data of artwork 1 of current track
        """

    init(post: @escaping (String) -> Void) { self.post = post }

    func start() {
        let center = DistributedNotificationCenter.default()
        for p in Self.players {
            center.addObserver(forName: .init(p.notification), object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        post("{\"t\":\"status\",\"enabled\":true}")
        refresh()
    }

    /// Send the whole current state again (the page has just (re)loaded or become visible).
    func resync() {
        queue.async {
            self.lastKey = nil; self.lastState = -1; self.lastApp = ""; self.lastArtKey = ""
            self.post("{\"t\":\"status\",\"enabled\":true}")
        }
        refresh()
    }

    func command(_ cmd: String) {
        queue.async {
            guard let p = self.activePlayer(), let verb = p.commands[cmd] else { return }
            _ = Self.run("tell application id \"\(p.id)\" to \(verb)")
        }
        // The player announces the change itself; this is only for players that are slow to.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.refresh() }
    }

    private static func isRunning(_ id: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
    }

    /// The running player that is playing; otherwise the first one running.
    private var lastActive: String?
    private func activePlayer() -> Player? {
        let running = Self.players.filter { Self.isRunning($0.id) }
        if let id = lastActive, playing, let p = running.first(where: { $0.id == id }) { return p }
        return running.first
    }

    private func refresh() {
        queue.async { self.read() }
    }

    private func schedule() {
        DispatchQueue.main.async { [self] in
            self.timer?.invalidate()
            self.timer = nil
            guard self.playing, !self.paused else { return }
            // Re-sync the position now and then (seeking in the player sends no notification).
            self.timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in self.refresh() }
            self.timer?.tolerance = 1
        }
    }

    private func read() {
        var result: NSAppleEventDescriptor?
        var player: Player?
        // Prefer a player that is actually playing.
        for p in Self.players where Self.isRunning(p.id) {
            guard let r = Self.run(p.script) else { continue }
            if player == nil || r.atIndex(1)?.stringValue == "playing" { player = p; result = r }
            if r.atIndex(1)?.stringValue == "playing" { break }
        }
        lastActive = player?.id

        guard let player, let r = result, r.numberOfItems >= 7 else {
            if lastKey != "" {
                lastKey = ""; lastState = 0; lastArtKey = ""
                post("{\"t\":\"properties\",\"title\":\"\",\"artist\":\"\",\"albumTitle\":\"\"}")
                post("{\"t\":\"playback\",\"state\":0}")
            }
            setPlaying(false)
            return
        }

        func s(_ i: Int) -> String { r.atIndex(i)?.stringValue ?? "" }
        func d(_ i: Int) -> Double { r.atIndex(i)?.doubleValue ?? 0 }
        let state = s(1) == "playing" ? 1 : s(1) == "paused" ? 2 : 0
        let key = s(2) + "\n" + s(3) + "\n" + s(4)

        if player.id != lastApp {
            lastApp = player.id
            post("{\"t\":\"controls\",\"playpause\":true,\"next\":true,\"prev\":true,\"app\":\(Json.str(player.id))}")
        }
        if key != lastKey {
            lastKey = key
            post("{\"t\":\"properties\",\"title\":\(Json.str(s(2))),\"artist\":\(Json.str(s(3)))," +
                 "\"albumTitle\":\(Json.str(s(4))),\"albumArtist\":\(Json.str(s(5)))}")
        }
        if key != lastArtKey {
            lastArtKey = key
            sendArtwork(player: player, url: s(8))
        }
        if state != lastState {
            lastState = state
            post("{\"t\":\"playback\",\"state\":\(state)}")
        }
        let dur = d(6), pos = min(max(d(7), 0), dur)
        if dur > 0 { post("{\"t\":\"timeline\",\"position\":\(Json.num(pos)),\"duration\":\(Json.num(dur))}") }
        setPlaying(state == 1)
    }

    private func setPlaying(_ on: Bool) {
        guard on != playing else { return }
        playing = on
        schedule()
    }

    private func sendArtwork(player: Player, url: String) {
        if player.id == "com.apple.Music" {
            if let data = Self.run(Self.musicArtwork)?.data, !data.isEmpty {
                post("{\"t\":\"thumbnail\",\"thumbnail\":\(Json.str(Self.dataURL(data)))}")
            } else { post("{\"t\":\"thumbnail\",\"thumbnail\":\"\"}") }
            return
        }
        // Spotify gives an address; the page needs the picture itself (it reads its colours).
        guard let u = URL(string: url), u.scheme == "https" else { post("{\"t\":\"thumbnail\",\"thumbnail\":\"\"}"); return }
        let key = lastArtKey
        URLSession.shared.dataTask(with: u) { data, _, _ in
            self.queue.async {
                guard key == self.lastArtKey else { return }        // the track changed meanwhile
                let thumb = data.map { Self.dataURL($0) } ?? ""
                self.post("{\"t\":\"thumbnail\",\"thumbnail\":\(Json.str(thumb))}")
            }
        }.resume()
    }

    private static func dataURL(_ data: Data) -> String {
        let type = data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
        return "data:\(type);base64," + data.base64EncodedString()
    }

    /// Runs a script with a short time limit; nil if the player refused, is busy or has no track.
    /// Compiled once (only ever on `queue`, and only while the player is running: compiling
    /// needs the player's own terminology).
    private static var compiled: [String: NSAppleScript] = [:]

    private static func run(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        guard let script = compiled[source] ?? NSAppleScript(source: "with timeout of 3 seconds\n\(source)\nend timeout") else { return nil }
        if compiled[source] == nil {
            guard script.compileAndReturnError(&error) else { return nil }
            compiled[source] = script
        }
        let r = script.executeAndReturnError(&error)
        return error == nil ? r : nil
    }
}
