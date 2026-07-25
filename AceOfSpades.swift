import SwiftUI
import AppKit
import SQLite3

// ─── Config ──────────────────────────────────────────────────────────────────
let ENGINE_NAME  = "aceofspades-engine"
let ENGINE_IMAGE = "aceofspades-engine:latest"        // built by ./build-engine.sh
let ENGINE_PORT  = 6878
let ENGINE_MEM   = "3g"                               // 1g default OOM-kills the engine under load
let ENGINE_MEM_BYTES: Int64 = 3 * 1024 * 1024 * 1024
let CONTAINER    = "/usr/local/bin/container"        // Apple native container runtime
let ENGINE_CACHE_DIR  = "/root/.ACEStream/.acestream_cache"   // engine's stream cache, inside the guest
let ENGINE_DISK_LIMIT: Int64 = 8 * 1024 * 1024 * 1024         // recreate the container past this
let API_URL      = "http://127.0.0.1:\(ENGINE_PORT)/webui/api/service?method=get_version"
let SCHEME       = "acestream://"
let EXAMPLE_HASH = "4b7c5f21b435d79c823e47572655a9c157a3ba12"
let VERSION      = "1.0"

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// ─── Logging ─────────────────────────────────────────────────────────────────
let logFile: String = FileManager.default.homeDirectoryForCurrentUser.path
    + "/Library/Logs/AceOfSpades.log"

func log(_ msg: String) {
    let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(msg)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    if !FileManager.default.fileExists(atPath: logFile) {
        FileManager.default.createFile(atPath: logFile, contents: nil)
    }
    if let h = FileHandle(forWritingAtPath: logFile) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    }
}

// ─── SQLite history store ────────────────────────────────────────────────────
let dbPath: String = {
    let dir = FileManager.default.homeDirectoryForCurrentUser.path
        + "/Library/Application Support/AceOfSpades"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir + "/aceofspades.db"
}()

struct HistoryItem: Identifiable {
    let id: Int64
    let hash: String      // the id/infohash value
    let kind: String      // "id" (content_id) or "infohash"
    let name: String
    let player: String
    let openedAt: Date
}

extension Notification.Name {
    static let aceHistory = Notification.Name("aceHistory")
    static let acePhase   = Notification.Name("acePhase")
}

// Broadcast a progress phase to the UI (and log it).
func setPhase(_ s: String) {
    if !s.isEmpty { log(s) }
    NotificationCenter.default.post(name: .acePhase, object: s)
}

final class DB {
    static let shared = DB()
    private var db: OpaquePointer?
    private let q = DispatchQueue(label: "aceofspades.db")

    private init() {
        if sqlite3_open(dbPath, &db) == SQLITE_OK {
            exec("""
                CREATE TABLE IF NOT EXISTS history (
                    id        INTEGER PRIMARY KEY AUTOINCREMENT,
                    hash      TEXT NOT NULL,
                    kind      TEXT DEFAULT 'id',
                    name      TEXT,
                    player    TEXT,
                    opened_at INTEGER NOT NULL
                );
                """)
            // Migrate older DBs that predate these columns.
            if !columnExists("history", "name") { exec("ALTER TABLE history ADD COLUMN name TEXT;") }
            if !columnExists("history", "kind") { exec("ALTER TABLE history ADD COLUMN kind TEXT DEFAULT 'id';") }
        } else {
            log("DB open failed at \(dbPath)")
        }
    }

    private func exec(_ sql: String) {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK, let e = err {
            log("DB exec error: \(String(cString: e))"); sqlite3_free(err)
        }
    }

    private func columnExists(_ table: String, _ col: String) -> Bool {
        var stmt: OpaquePointer?
        var found = false
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 1), String(cString: c) == col { found = true }
            }
        }
        sqlite3_finalize(stmt)
        return found
    }

    func add(hash: String, kind: String, name: String, player: String) {
        q.sync {
            // Dedup: drop any prior entry for this hash so only the latest remains.
            var del: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM history WHERE hash = ?;", -1, &del, nil) == SQLITE_OK {
                sqlite3_bind_text(del, 1, hash, -1, SQLITE_TRANSIENT)
                sqlite3_step(del)
            }
            sqlite3_finalize(del)

            var stmt: OpaquePointer?
            let sql = "INSERT INTO history (hash, kind, name, player, opened_at) VALUES (?, ?, ?, ?, ?);"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, hash, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, kind, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, name, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, player, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(stmt, 5, Int64(Date().timeIntervalSince1970))
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    func recent(_ limit: Int = 50) -> [HistoryItem] {
        q.sync {
            var stmt: OpaquePointer?
            var items: [HistoryItem] = []
            let sql = "SELECT id, hash, kind, name, player, opened_at FROM history ORDER BY id DESC LIMIT ?;"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = sqlite3_column_int64(stmt, 0)
                    let hash = String(cString: sqlite3_column_text(stmt, 1))
                    let kind = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "id"
                    let name = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                    let player = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
                    let ts = sqlite3_column_int64(stmt, 5)
                    items.append(HistoryItem(id: id, hash: hash, kind: kind, name: name, player: player,
                                             openedAt: Date(timeIntervalSince1970: Double(ts))))
                }
            }
            sqlite3_finalize(stmt)
            return items
        }
    }

    func clear() { q.sync { exec("DELETE FROM history;") } }
}

// ─── Subprocess ──────────────────────────────────────────────────────────────
@discardableResult
func run(_ path: String, _ args: [String]) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return (-1, "spawn failed: \(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func spawn(_ path: String, _ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardInput = FileHandle.nullDevice
    try? p.run()
}

// ─── Engine ──────────────────────────────────────────────────────────────────
func engineHealthy() -> Bool {
    guard let url = URL(string: API_URL) else { return false }
    var req = URLRequest(url: url); req.timeoutInterval = 3
    var ok = false
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { _, resp, _ in
        if let http = resp as? HTTPURLResponse, http.statusCode == 200 { ok = true }
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + 4)
    return ok
}

let engineLock = NSLock()
var appQuitting = false

func containerInstalled() -> Bool { FileManager.default.fileExists(atPath: CONTAINER) }

// Is the engine image already present locally?
func imageExists() -> Bool { run(CONTAINER, ["image", "inspect", ENGINE_IMAGE]).code == 0 }

// The Dockerfile build context, bundled inside the .app (Contents/Resources/engine).
func engineContextDir() -> String? {
    guard let u = Bundle.main.resourceURL?.appendingPathComponent("engine"),
          FileManager.default.fileExists(atPath: u.appendingPathComponent("Dockerfile").path)
    else { return nil }
    return u.path
}

// Build the engine image under the hood (first run). Downloads the base image +
// AceStream tarball; takes a few minutes.
func buildImage() -> Bool {
    guard let dir = engineContextDir() else { log("bundled engine/ context not found in app"); return false }
    _ = run(CONTAINER, ["builder", "start"])          // ensure BuildKit builder (idempotent)
    setPhase("Building engine image — first run, downloads a few hundred MB…")
    let r = run(CONTAINER, ["build", "--arch", "amd64", "-t", ENGINE_IMAGE, dir])
    if r.code != 0 { log("image build failed: \(r.out)"); return false }
    log("engine image built: \(ENGINE_IMAGE)")
    // BuildKit's helper container keeps a ~1 GB rootfs around forever and the app
    // builds once in its life. Drop it; `builder start` re-provisions on demand.
    // Only on success — a failed build gets retried on the next launch, and that
    // retry should not have to re-provision the builder first.
    _ = run(CONTAINER, ["builder", "delete"])
    return true
}

// Memory limit of the existing engine container, if any (from `container inspect`).
func containerMemoryBytes() -> Int64? {
    let r = run(CONTAINER, ["inspect", ENGINE_NAME])
    guard r.code == 0, let data = r.out.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
          let cfg = arr.first?["configuration"] as? [String: Any],
          let res = cfg["resources"] as? [String: Any] else { return nil }
    return (res["memoryInBytes"] as? NSNumber)?.int64Value
}

// ─── Disk hygiene ────────────────────────────────────────────────────────────
// The engine writes live streams to a disk cache inside the container and never
// prunes the files a finished session leaves behind, so the container's rootfs
// image grows without bound (36 GB seen in the wild). Reclaiming it takes two
// levers, because the rootfs is a sparse ext4 image that only ever grows —
// `fstrim` inside the guest is denied by the VM, so freeing a file in there
// never hands the blocks back to macOS:
//
//   1. purgeEngineCache() deletes the stale cache files, which keeps the ext4's
//      *logical* usage flat so the sparse image stops inflating further.
//   2. past ENGINE_DISK_LIMIT the container is deleted and recreated, which is
//      the only way to actually return the blocks.
//
// Recreating costs nothing user-visible: history lives in the host SQLite DB,
// and the engine regenerates device.key/resolver.db/playlists on first run.

func engineRootfsPath() -> String {
    FileManager.default.homeDirectoryForCurrentUser.path
        + "/Library/Application Support/com.apple.container/containers/"
        + ENGINE_NAME + "/rootfs.ext4"
}

// Blocks actually allocated to the rootfs image. st_size is useless here: the
// file is sparse and reports its 512 GB virtual size no matter how empty it is.
func engineDiskBytes() -> Int64 {
    var st = stat()
    guard lstat(engineRootfsPath(), &st) == 0 else { return 0 }
    return Int64(st.st_blocks) * 512
}

func humanBytes(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

// Drop the cache files of finished sessions. Needs a RUNNING container, so the
// only safe moment is engineStop(), after the session is stopped and before the
// container goes down. The freed size is logged: if upstream ever moves the
// cache path the glob silently matches nothing, and a "0 bytes" line is the
// only thing that would give that away.
func purgeEngineCache() {
    guard containerInstalled() else { return }
    let script = "s=$(du -sk '\(ENGINE_CACHE_DIR)' 2>/dev/null | cut -f1); "
               + "rm -f '\(ENGINE_CACHE_DIR)'/live.* 2>/dev/null; "
               + "echo purged-kb=${s:-0}; exit 0"
    let r = run(CONTAINER, ["exec", ENGINE_NAME, "sh", "-c", script])
    guard let line = r.out.split(whereSeparator: \.isNewline)
                          .last(where: { $0.hasPrefix("purged-kb=") }),
          let kb = Int64(line.dropFirst("purged-kb=".count)) else {
        log("engine cache purge skipped — container not running or exec failed")
        return
    }
    log("engine cache purge freed \(humanBytes(kb * 1024)) inside the container")
}

// Delete the container so the next start lays down a fresh rootfs image. Always
// via stop+delete, never rm -rf on the container directory, so the apiserver's
// state.json stays consistent — a phantom entry breaks `run --name`.
func recreateEngineContainer(_ why: String) {
    log("recreating engine container: \(why)")
    _ = run(CONTAINER, ["stop", ENGINE_NAME])
    _ = run(CONTAINER, ["delete", ENGINE_NAME])
}

func ensureEngine() {
    engineLock.lock()
    defer { setPhase(""); engineLock.unlock() }

    if engineHealthy() { log("engine already healthy on :\(ENGINE_PORT)"); return }
    guard containerInstalled() else {
        log("Apple container not installed at \(CONTAINER) — cannot start engine (see README).")
        return
    }

    setPhase("Starting container subsystem…")
    _ = run(CONTAINER, ["system", "start", "--enable-kernel-install"])   // first run: auto-install kernel

    // Containers created before the memory bump are capped at the 1 GiB default,
    // which OOM-kills the engine when streams are switched — recreate them.
    if let mem = containerMemoryBytes(), mem < ENGINE_MEM_BYTES {
        recreateEngineContainer("memory capped at \(mem / (1024 * 1024)) MB, want \(ENGINE_MEM)")
    }

    // The rootfs image only grows (see Disk hygiene). Once it is this big, start
    // from a clean one instead of dragging tens of gigabytes around forever.
    let disk = engineDiskBytes()
    if disk > ENGINE_DISK_LIMIT {
        setPhase("Reclaiming \(humanBytes(disk)) of engine disk cache…")
        recreateEngineContainer("rootfs grown to \(humanBytes(disk))")
    }

    let started = run(CONTAINER, ["start", ENGINE_NAME])
    if started.code != 0 {
        // No existing container — build the image if needed, then run fresh.
        if !imageExists() {
            log("engine image \(ENGINE_IMAGE) not present — building under the hood")
            guard buildImage() else { log("cannot start engine without image"); return }
        }
        setPhase("Launching engine container…")
        let r = run(CONTAINER, ["run", "-d", "--name", ENGINE_NAME,
                                "--arch", "amd64",
                                "--memory", ENGINE_MEM,
                                "-p", "127.0.0.1:\(ENGINE_PORT):6878",
                                ENGINE_IMAGE])
        if r.code != 0 { log("container run failed: \(r.out)"); return }
    } else {
        log("started existing container \(ENGINE_NAME)")
    }

    setPhase("Waiting for engine to come up…")
    for i in 1...90 {
        if engineHealthy() { log("engine healthy after \(i)s"); return }
        Thread.sleep(forTimeInterval: 1)
    }
    log("WARNING: engine not healthy in 90s")
}

func engineStop() {
    stopActiveSession()
    guard containerInstalled() else { return }
    purgeEngineCache()      // sessions are done, their cache files are dead weight
    log("stopping engine container \(ENGINE_NAME)")
    if run(CONTAINER, ["stop", ENGINE_NAME]).code != 0 {
        log("graceful stop failed — killing container")
        _ = run(CONTAINER, ["kill", ENGINE_NAME])
    }
}

// ─── Session lifecycle ───────────────────────────────────────────────────────
// The engine keeps a torrent session running per getstream request until it is
// explicitly stopped (or the engine dies). The app keeps exactly ONE playback
// session and stops it before starting the next — otherwise switching streams
// piles up sessions until the container hits its memory limit and the engine
// is OOM-killed.
struct EngineSession { let playbackURL: String; let commandURL: String? }

let sessionLock = NSLock()
var activeCommandURL: String?

// HLS playback (default OFF): the engine's HLS segmenter remuxes to a single
// program with ONE audio track (only preferred_audio_language is selectable),
// so multi-language channels lose their other tracks. Raw TS keeps all tracks;
// the mpv/IINA audio-track-switch silence (mpv#7498) is worked around with
// player flags instead (see Player.play).
func hlsEnabled() -> Bool {
    UserDefaults.standard.object(forKey: "hlsPlayback") as? Bool ?? false
}

// Start a session via format=json: the engine resolves the content and hands
// back a playback_url (for the player) and a command_url (to stop it later).
func startSession(value: String, param: String) -> EngineSession? {
    let endpoint = hlsEnabled() ? "manifest.m3u8" : "getstream"
    let s = "http://127.0.0.1:\(ENGINE_PORT)/ace/\(endpoint)?\(param)=\(value)&format=json"
    guard let url = URL(string: s) else { return nil }
    var out: EngineSession?
    let sem = DispatchSemaphore(value: 0)
    var req = URLRequest(url: url); req.timeoutInterval = 20
    URLSession.shared.dataTask(with: req) { data, _, _ in
        defer { sem.signal() }
        guard let data = data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["error"] == nil || obj["error"] is NSNull,
              let resp = obj["response"] as? [String: Any],
              let play = resp["playback_url"] as? String else { return }
        out = EngineSession(playbackURL: play, commandURL: resp["command_url"] as? String)
    }.resume()
    _ = sem.wait(timeout: .now() + 21)
    return out
}

// Stop the currently playing session (no-op when none). Safe to call with the
// engine down — the request just fails.
func stopActiveSession() {
    sessionLock.lock()
    let cmd = activeCommandURL
    activeCommandURL = nil
    sessionLock.unlock()
    guard let cmd = cmd, let u = URL(string: cmd + "?method=stop") else { return }
    log("stopping previous stream session")
    let sem = DispatchSemaphore(value: 0)
    var req = URLRequest(url: u); req.timeoutInterval = 5
    URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
    _ = sem.wait(timeout: .now() + 6)
}

// ─── Players ─────────────────────────────────────────────────────────────────
enum Launch { case bundle(String); case cli([String]) }

struct Player: Identifiable {
    let name: String
    let launch: Launch
    let brewToken: String
    let brewCask: Bool
    let site: String
    var id: String { name }

    var bundleID: String? { if case .bundle(let b) = launch { return b }; return nil }

    var installed: Bool {
        switch launch {
        case .bundle(let b): return NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) != nil
        case .cli(let ps):   return ps.contains { FileManager.default.isExecutableFile(atPath: $0) }
        }
    }

    // Workaround for mpv#7498: on live (unseekable) MPEG-TS, switching audio
    // tracks silences the stream because mpv waits for an A/V sync point the
    // broken TS timestamps never deliver. Starting audio unsynced plays the
    // new track immediately; the seekable cache lets refresh seeks work.
    static let mpvLiveFlags = ["initial-audio-sync=no", "demuxer-seekable-cache=yes"]

    func play(_ url: String) -> (code: Int32, out: String) {
        switch launch {
        case .bundle(let b):
            // IINA: prefer its bundled CLI so mpv flags can be passed through.
            if b == "com.colliderli.iina",
               let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) {
                let cli = app.appendingPathComponent("Contents/MacOS/iina-cli").path
                if FileManager.default.isExecutableFile(atPath: cli) {
                    // --no-stdin is required: without it iina-cli assumes our
                    // null stdin is piped media and IINA blocks reading it
                    // forever instead of opening the URL.
                    spawn(cli, ["--no-stdin"] + Player.mpvLiveFlags.map { "--mpv-\($0)" } + [url])
                    return (0, "")
                }
            }
            return run("/usr/bin/open", ["-b", b, url])
        case .cli(let ps):
            guard let bin = ps.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            else { return (-1, "\(name) not installed") }
            spawn(bin, ["--force-window=yes"] + Player.mpvLiveFlags.map { "--\($0)" } + [url])
            return (0, "")
        }
    }
}

// QuickTime omitted: cannot play raw MPEG-TS over HTTP.
let PLAYERS: [Player] = [
    Player(name: "IINA", launch: .bundle("com.colliderli.iina"),
           brewToken: "iina", brewCask: true, site: "https://iina.io"),
    Player(name: "VLC",  launch: .bundle("org.videolan.vlc"),
           brewToken: "vlc",  brewCask: true, site: "https://www.videolan.org/vlc/"),
    Player(name: "mpv",  launch: .cli(["/opt/homebrew/bin/mpv", "/usr/local/bin/mpv"]),
           brewToken: "mpv",  brewCask: false, site: "https://mpv.io"),
]

func selectedPlayer() -> Player {
    let name = UserDefaults.standard.string(forKey: "player") ?? "IINA"
    return PLAYERS.first { $0.name == name } ?? PLAYERS[0]
}

func appIcon(_ bundleID: String) -> NSImage? {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
    return NSWorkspace.shared.icon(forFile: url.path)
}

func installPlayer(_ p: Player) {
    let brews = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
    guard let brew = brews.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
        _ = run("/usr/bin/open", [p.site]); return
    }
    let cmd = p.brewCask ? "\(brew) install --cask \(p.brewToken)" : "\(brew) install \(p.brewToken)"
    let script = """
    #!/bin/bash
    echo "Installing \(p.name) via Homebrew…"
    \(cmd)
    echo
    echo "Done — you can close this window."
    """
    let path = NSTemporaryDirectory() + "aceofspades-install-\(p.name).command"
    try? script.write(toFile: path, atomically: true, encoding: .utf8)
    _ = run("/bin/chmod", ["+x", path])
    _ = run("/usr/bin/open", [path])
}

// ─── Metadata ────────────────────────────────────────────────────────────────
// AceStream exposes the channel/stream name via get_media_files once the engine
// has resolved the content. Poll briefly since a fresh hash needs a moment.
func queryName(_ hash: String) -> String? {
    let s = "http://127.0.0.1:\(ENGINE_PORT)/server/api?api_version=3&method=get_media_files&content_id=\(hash)"
    guard let url = URL(string: s) else { return nil }
    var name: String?
    let sem = DispatchSemaphore(value: 0)
    var req = URLRequest(url: url); req.timeoutInterval = 5
    URLSession.shared.dataTask(with: req) { data, _, _ in
        defer { sem.signal() }
        guard let data = data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any] else { return }
        name = result["name"] as? String
    }.resume()
    _ = sem.wait(timeout: .now() + 6)
    return name
}

func fetchName(_ hash: String) -> String {
    for _ in 0..<5 {
        if let n = queryName(hash), !n.isEmpty { return n }
        Thread.sleep(forTimeInterval: 1)
    }
    return ""
}

// ─── URL handling ────────────────────────────────────────────────────────────
// Core open path. `param` is "id" (content_id, from acestream:// links) or
// "infohash" (from search results) — they are DIFFERENT values and the engine
// needs the matching query parameter or it returns "failed to load content".
func openStream(value: String, param: String, knownName: String?) {
    guard !value.isEmpty else { log("ERROR: empty stream id"); return }
    ensureEngine()

    // Free the previous stream first so sessions never pile up in the engine.
    stopActiveSession()

    let stream: String
    if let session = startSession(value: value, param: param) {
        sessionLock.lock()
        activeCommandURL = session.commandURL
        sessionLock.unlock()
        stream = session.playbackURL
    } else {
        log("WARNING: session start (format=json) failed — falling back to direct getstream")
        stream = "http://127.0.0.1:\(ENGINE_PORT)/ace/getstream?\(param)=\(value)"
    }

    let player = selectedPlayer()
    log("opening \(player.name) [\(param)=\(value)]: \(stream)")
    let r = player.play(stream)
    if r.code != 0 {
        log("\(player.name) failed: \(r.out) — fallback `open -a IINA`")
        _ = run("/usr/bin/open", ["-a", "IINA", stream])
    }
    // Resolve a name only for content_ids we don't already have one for.
    let name = knownName ?? (param == "id" ? fetchName(value) : "")
    log("stream name: \(name.isEmpty ? "(unknown)" : name)")
    DB.shared.add(hash: value, kind: param, name: name, player: player.name)
    NotificationCenter.default.post(name: .aceHistory, object: nil)
}

// acestream:// links from the browser carry a content_id → param "id".
func handle(_ raw: String) {
    log("received: \(raw)")
    var s = raw
    if s.lowercased().hasPrefix(SCHEME) { s = String(s.dropFirst(SCHEME.count)) }
    if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
    if let h = s.firstIndex(of: "#") { s = String(s[..<h]) }
    s = s.trimmingCharacters(in: CharacterSet(charactersIn: "/ \n\t"))
    openStream(value: s, param: "id", knownName: nil)
}

// ─── Search (hidden easter egg) ──────────────────────────────────────────────
struct SearchResult: Identifiable {
    let id = UUID()
    let name: String
    let hash: String       // content_id (plays via ?id=)
    let kind: String       // "id" or "infohash"
    let category: String
}

// Official AceStream content categories (engine `method=search&category=`).
let CATEGORIES: [(id: String, label: String)] = [
    ("informational", "Informational"), ("entertaining", "Entertainment"),
    ("educational", "Educational"), ("movies", "Movies"),
    ("documentaries", "Documentaries"), ("sport", "Sport"),
    ("fashion", "Fashion"), ("music", "Music"), ("regional", "Regional"),
    ("ethnic", "Ethnic"), ("religion", "Religion"), ("teleshop", "Teleshop"),
    ("erotic_18_plus", "Erotic 18+"), ("other_18_plus", "Other 18+"),
    ("cyber_games", "Cyber Games"), ("amateur", "Amateur"), ("webcam", "Webcam"),
]

// Search the AceStream network via the official local engine API (name query
// and/or category filter). Results are infohashes; playback converts each to a
// content_id (get_content_id) and plays via ?id=, which resolves far more
// reliably than ?infohash= — no third-party site needed.
func searchChannels(query: String, category: String) -> [SearchResult] {
    var s = "http://127.0.0.1:\(ENGINE_PORT)/server/api?api_version=3&method=search&page=0"
    let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
    s += "&query=\(q)"
    if !category.isEmpty { s += "&category=\(category)" }
    guard let url = URL(string: s) else { return [] }

    var out: [SearchResult] = []
    let sem = DispatchSemaphore(value: 0)
    var req = URLRequest(url: url); req.timeoutInterval = 8
    URLSession.shared.dataTask(with: req) { data, _, _ in
        defer { sem.signal() }
        guard let data = data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let results = result["results"] as? [[String: Any]] else { return }
        for r in results {
            guard let items = r["items"] as? [[String: Any]], let first = items.first,
                  let ih = first["infohash"] as? String else { continue }
            let name = (first["name"] as? String) ?? (r["name"] as? String) ?? "Unknown"
            let country = (first["countries"] as? [String])?.first?.uppercased() ?? ""
            out.append(SearchResult(name: name, hash: ih, kind: "infohash", category: country))
        }
    }.resume()
    _ = sem.wait(timeout: .now() + 9)
    return out
}

// Convert an infohash to a content_id (engine get_content_id) — cheap, no session.
func getContentId(_ infohash: String) async -> String? {
    let s = "http://127.0.0.1:\(ENGINE_PORT)/server/api?api_version=3&method=get_content_id&infohash=\(infohash)"
    guard let url = URL(string: s) else { return nil }
    if let (data, _) = try? await pingSession.data(from: url),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let result = obj["result"] as? [String: Any],
       let cid = result["content_id"] as? String, !cid.isEmpty {
        return cid
    }
    return nil
}

// ─── Liveness ping ───────────────────────────────────────────────────────────
enum Liveness { case unknown, checking, alive, dead }

// Dedicated session — async (no blocked threads) and capped at 8 parallel
// connections to the engine, so many results probe concurrently.
let pingSession: URLSession = {
    let c = URLSessionConfiguration.default
    c.httpMaximumConnectionsPerHost = 4    // gentle on the engine (sessions are heavy)
    c.timeoutIntervalForRequest = 13
    return URLSession(configuration: c)
}()

// Start a session, see if it resolves, then stop it — no player launched.
// Runs in a DETACHED task on purpose: the caller is a SwiftUI .task that gets
// cancelled when the row disappears (e.g. switching category mid-probe). A
// cancelled probe that already started an engine session but never sent the
// stop would leak that session — enough leaks and the engine OOM-dies.
// Detaching guarantees start and stop always run as a pair.
func pingChannel(value: String, param: String) async -> Bool {
    let probe = Task.detached { () -> Bool in
        let s = "http://127.0.0.1:\(ENGINE_PORT)/ace/getstream?\(param)=\(value)&format=json"
        guard let url = URL(string: s) else { return false }
        var alive = false
        var cmd: String?
        if let (data, _) = try? await pingSession.data(from: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let errOK = obj["error"] == nil || obj["error"] is NSNull
            if errOK, let resp = obj["response"] as? [String: Any] {
                alive = true
                cmd = resp["command_url"] as? String
            }
        }
        // Free the probe session so it doesn't keep downloading.
        if let c = cmd, let u = URL(string: c + "?method=stop") {
            _ = try? await pingSession.data(from: u)
        }
        return alive
    }
    return await probe.value
}

func checkLive(value: String, kind: String) async -> Bool {
    // Probe via content_id (resolves more reliably than infohash).
    if kind == "infohash", let cid = await getContentId(value) {
        return await pingChannel(value: cid, param: "id")
    }
    return await pingChannel(value: value, param: kind)
}

// ─── Store ───────────────────────────────────────────────────────────────────
enum AppTab { case home, settings, about, search }

@MainActor
final class Store: ObservableObject {
    static let shared = Store()
    @Published var engineUp = false
    @Published var busy = false
    @Published private(set) var selected: String
    @Published var hasContainer = containerInstalled()
    @Published var history: [HistoryItem] = []
    @Published var phase = ""
    @Published var engineDisk = engineDiskBytes()
    @Published var onboarded: Bool
    @Published var searchUnlocked: Bool
    @Published var tab: AppTab = .home
    @Published var playerExpanded = false
    @Published var hlsPlayback = hlsEnabled() {
        didSet { UserDefaults.standard.set(hlsPlayback, forKey: "hlsPlayback") }
    }

    private init() {
        selected = UserDefaults.standard.string(forKey: "player") ?? "IINA"
        onboarded = UserDefaults.standard.bool(forKey: "onboarded")
        searchUnlocked = UserDefaults.standard.bool(forKey: "searchUnlocked")
        history = DB.shared.recent()
        NotificationCenter.default.addObserver(forName: .aceHistory, object: nil, queue: .main) { _ in
            Task { @MainActor in Store.shared.history = DB.shared.recent() }
        }
        NotificationCenter.default.addObserver(forName: .acePhase, object: nil, queue: .main) { note in
            let s = (note.object as? String) ?? ""
            Task { @MainActor in Store.shared.phase = s }
        }
        poll()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task.detached {
                let up = engineHealthy()
                let disk = engineDiskBytes()
                await MainActor.run { Store.shared.noteHealth(up, disk: disk) }
            }
        }
    }

    // Auto-recovery: if the engine dies mid-stream (crash, container exit),
    // restart it instead of staying dead until the next manual open. Requires
    // 3 consecutive failed health checks (~9s) to avoid restarting on a single
    // slow response, and at most one attempt per minute.
    private var healthMisses = 0
    private var lastAutoRestart = Date.distantPast
    func noteHealth(_ up: Bool, disk: Int64) {
        engineUp = up
        if disk != engineDisk { engineDisk = disk }
        if up { healthMisses = 0; return }
        guard hasContainer, !busy, !appQuitting, phase.isEmpty else { return }
        healthMisses += 1
        if healthMisses >= 3, Date().timeIntervalSince(lastAutoRestart) > 60 {
            healthMisses = 0
            lastAutoRestart = Date()
            log("engine unreachable for ~9s — auto-restarting")
            Task.detached { ensureEngine() }
        }
    }

    private func poll() {
        Task.detached { let up = engineHealthy(); await MainActor.run { Store.shared.engineUp = up } }
    }

    func setPlayer(_ n: String) { selected = n; UserDefaults.standard.set(n, forKey: "player") }
    func recheck() { objectWillChange.send(); hasContainer = containerInstalled() }

    func start() {
        guard hasContainer else { return }
        busy = true
        Task.detached {
            ensureEngine(); let up = engineHealthy()
            await MainActor.run { Store.shared.engineUp = up; Store.shared.busy = false }
        }
    }
    func restart() {
        busy = true
        Task.detached {
            engineStop(); ensureEngine(); let up = engineHealthy()
            await MainActor.run { Store.shared.engineUp = up; Store.shared.busy = false }
        }
    }

    // Purge the stream cache and rebuild the container from a clean rootfs. This
    // is what actually returns the disk to macOS, so it restarts the engine and
    // interrupts whatever is playing.
    func cleanEngineDisk() {
        guard hasContainer else { return }
        busy = true
        Task.detached {
            let before = engineDiskBytes()
            setPhase("Reclaiming \(humanBytes(before)) of engine disk cache…")
            engineStop()                                            // purges the cache dir first
            recreateEngineContainer("cleaning requested from Settings")
            ensureEngine()
            let after = engineDiskBytes(), up = engineHealthy()
            log("engine disk: \(humanBytes(before)) → \(humanBytes(after))")
            await MainActor.run {
                Store.shared.engineUp = up
                Store.shared.engineDisk = after
                Store.shared.busy = false
            }
        }
    }
    func test()                  { Task.detached { handle("\(SCHEME)\(EXAMPLE_HASH)") } }
    func reopen(_ item: HistoryItem) {
        Task.detached { openStream(value: item.hash, param: item.kind, knownName: item.name) }
    }
    func playSearch(_ r: SearchResult) {
        Task.detached {
            var value = r.hash, param = r.kind
            if r.kind == "infohash", let cid = await getContentId(r.hash) { value = cid; param = "id" }
            openStream(value: value, param: param, knownName: r.name)
        }
    }
    func clearHistory()      { DB.shared.clear(); history = [] }

    func finishOnboarding() {
        onboarded = true; UserDefaults.standard.set(true, forKey: "onboarded"); tab = .home
    }
    func resetOnboarding() {
        onboarded = false; UserDefaults.standard.set(false, forKey: "onboarded")
    }
    func unlockSearch() {
        guard !searchUnlocked else { tab = .search; return }
        searchUnlocked = true; UserDefaults.standard.set(true, forKey: "searchUnlocked"); tab = .search
    }
}

let timeFmt: DateFormatter = {
    let f = DateFormatter(); f.dateFormat = "MMM d · HH:mm"; return f
}()

func brandImage(_ name: String) -> Image {
    if let p = Bundle.main.resourceURL?.appendingPathComponent(name).path,
       let ns = NSImage(contentsOfFile: p) { return Image(nsImage: ns) }
    return Image(systemName: "suit.spade.fill")
}

// ─── Reusable views ──────────────────────────────────────────────────────────
struct StatusPill: View {
    let up: Bool
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(up ? Color.green : Color.red).frame(width: 8, height: 8)
            Text(up ? "Running" : "Stopped").font(.caption.bold())
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Capsule().fill((up ? Color.green : Color.red).opacity(0.15)))
    }
}

struct Card<C: View>: View {
    let title: String?
    @ViewBuilder var content: C
    init(_ title: String? = nil, @ViewBuilder content: () -> C) {
        self.title = title; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let t = title {
                Text(t.uppercased()).font(.caption.bold()).foregroundStyle(.secondary)
            }
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

struct EngineRow: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle().fill(store.engineUp ? Color.green : Color.red).frame(width: 12, height: 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.engineUp ? "Running" : "Stopped").fontWeight(.semibold)
                    Text("127.0.0.1:" + String(ENGINE_PORT)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if store.busy || !store.phase.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    if !store.engineUp {
                        Button("Start") { store.start() }.disabled(!store.hasContainer)
                    }
                    Button("Restart") { store.restart() }.disabled(!store.hasContainer)
                }
            }
            if !store.phase.isEmpty {
                Text(store.phase).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// Disk the engine container is holding, plus a manual reclaim. Growth is capped
// automatically at ENGINE_DISK_LIMIT on the next engine start; this is the button
// for when you want the space back right now.
struct EngineDiskRow: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "internaldrive")
                .font(.title3).frame(width: 20).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.engineDisk > 0 ? "Using \(humanBytes(store.engineDisk))" : "No engine disk yet")
                    .fontWeight(.medium)
                Text("Stream cache. Reclaimed automatically past \(humanBytes(ENGINE_DISK_LIMIT)); cleaning restarts the engine.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Clean") { store.cleanEngineDisk() }
                .controlSize(.small)
                .disabled(store.busy || !store.hasContainer || store.engineDisk == 0)
        }
    }
}

struct PlayerRow: View {
    @ObservedObject var store = Store.shared
    let p: Player
    var body: some View {
        HStack(spacing: 10) {
            if let bid = p.bundleID, let icon = appIcon(bid) {
                Image(nsImage: icon).resizable().frame(width: 26, height: 26)
            } else {
                Image(systemName: "play.rectangle.fill")
                    .font(.title3).frame(width: 26, height: 26).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(p.name).fontWeight(.medium)
                Text(p.installed ? "Installed" : "Not installed")
                    .font(.caption).foregroundStyle(p.installed ? .green : .secondary)
            }
            Spacer()
            if p.installed {
                Image(systemName: store.selected == p.name ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(store.selected == p.name ? Color.accentColor : .secondary)
            } else {
                Button("Install") { installPlayer(p); store.recheck() }
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .opacity(p.installed ? 1 : 0.6)
        .onTapGesture { if p.installed { store.setPlayer(p.name) } }
    }
}

struct PlayerList: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        VStack(spacing: 0) {
            ForEach(PLAYERS) { p in
                PlayerRow(p: p)
                if p.id != PLAYERS.last?.id { Divider() }
            }
            HStack {
                Spacer()
                Button("Recheck") { store.recheck() }.buttonStyle(.borderless).controlSize(.small)
            }
        }
    }
}

struct RuntimeRow: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        if store.hasContainer {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                Text("Apple container installed").fontWeight(.medium)
                Spacer()
                Button("Recheck") { store.recheck() }.buttonStyle(.borderless).controlSize(.small)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Apple container required").fontWeight(.medium)
                }
                Text("The engine runs in a native Linux container. Needs macOS 26 + Apple Silicon.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Download…") {
                        _ = run("/usr/bin/open", ["https://github.com/apple/container/releases"])
                    }.buttonStyle(.borderedProminent)
                    Button("I installed it — Recheck") { store.recheck() }
                }
            }
        }
    }
}

struct RecentRow: View {
    @ObservedObject var store = Store.shared
    let item: HistoryItem
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "play.circle.fill").foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name.isEmpty ? "Unknown stream" : item.name)
                    .fontWeight(.medium).lineLimit(1)
                Text("\(String(item.hash.prefix(10)))… · \(item.player) · \(timeFmt.string(from: item.openedAt))")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { store.reopen(item) } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.accentColor.opacity(0.14)))
            }
            .buttonStyle(.plain).help("Re-open")
        }
        .frame(height: 44)
    }
}

struct RecentList: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        if store.history.isEmpty {
            Text("No streams opened yet.").font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(store.history) { item in
                        RecentRow(item: item)
                        if item.id != store.history.last?.id { Divider() }
                    }
                }
            }
            // Row height is fixed at 44 (+1 divider) so the visible area always
            // ends on a row boundary instead of clipping one mid-row.
            .frame(height: min(CGFloat(max(store.history.count, 1)) * 45 - 1, 224))
            HStack {
                Text("\(store.history.count) stream\(store.history.count == 1 ? "" : "s")")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Clear history") { store.clearHistory() }.buttonStyle(.borderless).controlSize(.small)
            }
        }
    }
}

// ─── Menu bar ────────────────────────────────────────────────────────────────
struct BarLabel: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        Image(systemName: store.engineUp
              ? "dot.radiowaves.left.and.right"
              : "antenna.radiowaves.left.and.right.slash")
    }
}

struct MenuBar: View {
    @ObservedObject var store = Store.shared
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(store.engineUp ? "● Engine running · :" + String(ENGINE_PORT) : "○ Engine stopped")
        Divider()
        Button("Open AceOfSpades…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "dashboard")
        }
        Button(store.engineUp ? "Restart engine" : "Start engine") {
            store.engineUp ? store.restart() : store.start()
        }
        Divider()
        Button("Quit AceOfSpades") { NSApp.terminate(nil) }
    }
}

// ─── Onboarding ──────────────────────────────────────────────────────────────
struct OnboardingView: View {
    @ObservedObject var store = Store.shared
    @State private var step = 0   // 0 welcome · 1 runtime · 2 player · 3 done

    var body: some View {
        VStack(spacing: 0) {
            ScrollView { content.padding(.horizontal, 28).padding(.top, 28) }
            Spacer(minLength: 0)
            footer.padding(20)
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case 0:
            VStack(spacing: 14) {
                brandImage("logo-text.png").resizable().scaledToFit().frame(height: 150)
                Text("Welcome to AceOfSpades").font(.title.bold())
                Text("Click any acestream:// link in your browser and it plays instantly in your favourite player. Let's set it up.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
        case 1:
            VStack(alignment: .leading, spacing: 14) {
                stepTitle("Streaming engine", "The AceStream engine runs in a native Apple container.")
                Card { RuntimeRow() }
                if store.hasContainer {
                    Card {
                        HStack(spacing: 10) {
                            Circle().fill(store.engineUp ? .green : .orange).frame(width: 12, height: 12)
                            Text(store.engineUp ? "Engine ready" : "Engine not started yet").fontWeight(.medium)
                            Spacer()
                            if store.busy || !store.phase.isEmpty { ProgressView().controlSize(.small) }
                            else if !store.engineUp { Button("Set up now") { store.start() } }
                        }
                    }
                    if !store.phase.isEmpty {
                        Text(store.phase).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        case 2:
            VStack(alignment: .leading, spacing: 14) {
                stepTitle("Choose your player", "Pick where streams open. You can change this anytime.")
                Card { PlayerList() }
            }
        default:
            VStack(spacing: 14) {
                brandImage("logo.png").resizable().scaledToFit().frame(height: 120)
                Text("You're all set").font(.title.bold())
                Text("Click an acestream:// link to start watching. AceOfSpades lives in your menu bar.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
        }
    }

    private func stepTitle(_ t: String, _ s: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t).font(.title2.bold())
            Text(s).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            if step > 0 { Button("Back") { step -= 1 } }
            Spacer()
            HStack(spacing: 6) {
                ForEach(0..<4) { i in
                    Circle().fill(i == step ? Color.accentColor : Color.secondary.opacity(0.3))
                        .frame(width: 7, height: 7)
                }
            }
            Spacer()
            if step < 3 {
                Button(step == 0 ? "Get Started" : "Next") { step += 1 }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Start using AceOfSpades") { store.finishOnboarding() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

// ─── Main (tabbed) ───────────────────────────────────────────────────────────
struct TabButton: View {
    @ObservedObject var store = Store.shared
    let title: String
    let icon: String
    let tab: AppTab
    @State private var hovering = false

    var body: some View {
        let active = store.tab == tab
        Button { store.tab = tab } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.body)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(Rectangle())            // whole cell is clickable, not just the glyph
            .background(
                RoundedRectangle(cornerRadius: 8).fill(
                    active ? Color.accentColor.opacity(0.18)
                           : (hovering ? Color.secondary.opacity(0.14) : Color.clear))
            )
            .foregroundStyle(active ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.12), value: hovering)
    }
}

struct TabBar: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        HStack(spacing: 4) {
            TabButton(title: "Home", icon: "house", tab: .home)
            TabButton(title: "Settings", icon: "gearshape", tab: .settings)
            TabButton(title: "About", icon: "info.circle", tab: .about)
            if store.searchUnlocked {
                TabButton(title: "Search", icon: "magnifyingglass", tab: .search)
            }
        }
        .padding(8)
    }
}

struct MainView: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        VStack(spacing: 0) {
            TabBar()
            Divider()
            ScrollView { tabContent.padding(16) }
        }
    }
    @ViewBuilder private var tabContent: some View {
        switch store.tab {
        case .home:     HomeTab()
        case .settings: SettingsTab()
        case .about:    AboutTab()
        case .search:   SearchTab()
        }
    }
}

struct HomeTab: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("AceOfSpades").font(.title2.bold())
                Spacer()
                StatusPill(up: store.engineUp)
            }
            if !store.hasContainer { Card { RuntimeRow() } }
            Card("Engine") { EngineRow() }
            Card("Player") {
                if store.playerExpanded {
                    PlayerList()
                    Button("Done") { store.playerExpanded = false }
                        .buttonStyle(.borderless).controlSize(.small)
                } else {
                    HStack(spacing: 10) {
                        let p = selectedPlayer()
                        if let bid = p.bundleID, let icon = appIcon(bid) {
                            Image(nsImage: icon).resizable().frame(width: 26, height: 26)
                        } else {
                            Image(systemName: "play.rectangle.fill").font(.title3)
                                .frame(width: 26, height: 26).foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.name).fontWeight(.medium)
                            Text(p.installed ? "Default player" : "Not installed")
                                .font(.caption).foregroundStyle(p.installed ? Color.secondary : Color.orange)
                        }
                        Spacer()
                        Button("Change") { store.playerExpanded = true }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                }
            }
            Card("Recent") { RecentList() }
            HStack {
                Button { store.test() } label: { Label("Test", systemImage: "play.fill") }
                Spacer()
                Button("Logs") { _ = run("/usr/bin/open", [logFile]) }.buttonStyle(.borderless)
            }.controlSize(.small)
        }
    }
}

struct SettingsTab: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Settings").font(.title2.bold())
            Card("Streaming engine (Apple container)") {
                RuntimeRow()
                Divider()
                EngineRow()
                Divider()
                EngineDiskRow()
            }
            Card("Player") { PlayerList() }
            Card("Playback") {
                Toggle(isOn: $store.hlsPlayback) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Play via HLS").fontWeight(.medium)
                        Text("Smoother playback, but keeps only ONE audio track per channel. Leave off to keep all audio languages (raw TS).")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
            }
            Card("App") {
                HStack {
                    Button("Replay setup") { store.resetOnboarding() }
                    Spacer()
                    Button("Open logs") { _ = run("/usr/bin/open", [logFile]) }
                }.controlSize(.small)
            }
        }
    }
}

struct AboutTab: View {
    @ObservedObject var store = Store.shared
    @State private var taps = 0
    var body: some View {
        VStack(spacing: 14) {
            brandImage("logo-text.png").resizable().scaledToFit().frame(height: 140)
                .contentShape(Rectangle())
                .onTapGesture {
                    taps += 1
                    if taps >= 5 { store.unlockSearch() }
                }
            Text("AceOfSpades v\(VERSION)").font(.headline)
            Text("A native macOS handler for acestream:// links. Boots a Linux AceStream engine in an Apple container and plays streams in your chosen player.")
                .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
            if store.searchUnlocked {
                Label("Search unlocked", systemImage: "sparkles")
                    .font(.caption).foregroundStyle(Color.accentColor)
            }
            VStack(alignment: .leading, spacing: 6) {
                aboutLink("AceStream engine", "blaise-io/acelink", "https://github.com/blaise-io/acelink")
                aboutLink("Container runtime", "apple/container", "https://github.com/apple/container")
                aboutLink("Default player", "IINA", "https://iina.io")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
            Spacer(minLength: 0)
        }
    }
    private func aboutLink(_ label: String, _ name: String, _ url: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Button(name) { _ = run("/usr/bin/open", [url]) }.buttonStyle(.link)
        }.font(.callout)
    }
}

struct SearchTab: View {
    @ObservedObject var store = Store.shared
    @State private var query = ""
    @State private var category = ""
    @State private var results: [SearchResult] = []
    @State private var searching = false
    @State private var didSearch = false
    @State private var liveness: [String: Liveness] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Search").font(.title2.bold())

            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search live channels…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { category = ""; doSearch() }
                Button("Search") { category = ""; doSearch() }.disabled(query.isEmpty)
            }

            // Category browser
            Text("CATEGORIES").font(.caption.bold()).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(CATEGORIES, id: \.id) { c in
                        Button {
                            query = ""; category = c.id; doSearch()
                        } label: {
                            Text(c.label).font(.caption)
                                .padding(.horizontal, 11).padding(.vertical, 5)
                                .background(Capsule().fill(category == c.id
                                    ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12)))
                                .overlay(Capsule().stroke(category == c.id
                                    ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: 1))
                                .foregroundStyle(category == c.id ? Color.accentColor : Color.primary)
                        }.buttonStyle(.plain)
                    }
                }
            }

            if searching {
                HStack { ProgressView().controlSize(.small); Text("Searching…").foregroundStyle(.secondary) }
                    .padding(.vertical, 8)
            } else if results.isEmpty {
                Text(didSearch ? "No results." : "Search by name, or pick a category to browse.")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
            } else {
                ForEach(results) { r in
                    HStack(spacing: 9) {
                        liveDot(liveness[r.hash] ?? .unknown)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(r.name).fontWeight(.medium).lineLimit(1)
                            Text([r.category, String(r.hash.prefix(10)) + "…"]
                                    .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button { store.playSearch(r) } label: { Image(systemName: "play.fill") }
                            .buttonStyle(.borderless).help("Play")
                    }
                    .padding(.vertical, 4)
                    .opacity((liveness[r.hash] ?? .unknown) == .dead ? 0.5 : 1)
                    .task(id: r.id) {
                        guard liveness[r.hash] == nil else { return }
                        liveness[r.hash] = .checking
                        let ok = await checkLive(value: r.hash, kind: r.kind)
                        liveness[r.hash] = ok ? .alive : .dead
                    }
                    Divider()
                }
            }
        }
    }

    @ViewBuilder private func liveDot(_ l: Liveness) -> some View {
        switch l {
        case .unknown:  Image(systemName: "circle").foregroundStyle(.secondary.opacity(0.5))
        case .checking: ProgressView().controlSize(.small)
        case .alive:    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .dead:     Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    private func doSearch() {
        searching = true; didSearch = true
        results = []; liveness = [:]
        let q = query, c = category
        Task.detached {
            let r = searchChannels(query: q, category: c)
            await MainActor.run { results = r; searching = false }
        }
    }
}

// ─── Root ────────────────────────────────────────────────────────────────────
struct RootView: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        Group {
            if store.onboarded { MainView() } else { OnboardingView() }
        }
        .frame(width: 440, height: 640)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// ─── App lifecycle ───────────────────────────────────────────────────────────
final class AppDelegate: NSObject, NSApplicationDelegate {

    func applicationWillFinishLaunching(_ note: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        log("AceOfSpades UI up — starting engine")
        Task.detached { ensureEngine() }
    }

    // Closing the window keeps the app alive in the menu bar (engine stays up).
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }

    // Quit → stop engine, then exit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        appQuitting = true
        log("quitting — stopping engine")
        Task.detached {
            engineStop()
            await MainActor.run { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    @objc func handleGetURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue
        else { log("GetURL event had no URL"); return }
        Task.detached { handle(url) }
    }
}

@main
struct AceOfSpadesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("AceOfSpades", id: "dashboard") { RootView() }
            .windowResizability(.contentSize)
        MenuBarExtra { MenuBar() } label: { BarLabel() }
    }
}
