import SwiftUI
import AppKit
import CryptoKit
import CoreImage
import Combine
import UniformTypeIdentifiers

// MARK: - Data

struct Track: Equatable {
    var title, artist, album: String
    var duration: Double
    var source: String   // display name
    var app: String      // bundle id, used for seeking/controls
    var artURL = ""      // from Spotify / YouTube; empty → iTunes Search lookup
    var swappable = false   // YouTube "X - Y" title: might be "Song - Artist" instead of "Artist - Song"
    var key: String { "\(artist)|\(title)".lowercased() }
    var swapped: Track { var t = self; (t.title, t.artist, t.swappable) = (artist, title, false); return t }
}

/// Loose name match: case and punctuation ignored, and one may contain the other ("Evil" ~ "Evil Neuro").
func sameName(_ a: String, _ b: String) -> Bool {
    let n = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber } }
    let x = n(a), y = n(b)
    return !x.isEmpty && !y.isEmpty && (x.contains(y) || y.contains(x))
}

/// True when LRCLIB results only know this song the other way round (title and artist swapped).
func shouldSwap(_ results: [(track: String, artist: String)], title: String, artist: String) -> Bool {
    let asIs = results.contains { sameName($0.track, title) && sameName($0.artist, artist) }
    let flipped = results.contains { sameName($0.track, artist) && sameName($0.artist, title) }
    return flipped && !asIs
}

/// "[al: Album]" → "Album".
func lrcTag(_ tag: String, in s: String) -> String? {
    guard let r = s.range(of: #"(?m)^\[\#(tag):\s*([^\]]*?)\s*\]"#, options: .regularExpression) else { return nil }
    let v = s[r].drop { $0 != ":" }.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
    return v.isEmpty ? nil : v
}

struct Word { let time: Double; let text: String; var end: Double? = nil }   // end: when the word stops (held notes)
struct Line: Identifiable { let id: Int; let time: Double; let text: String; var words: [Word] = [] }

/// Word-synced ("enhanced") LRC: "<00:12.00>Hello <00:12.40>world". Text before the first tag starts with the line.
/// No tags → no words, and the line highlights as a whole.
func parseWords(_ s: String, lineTime: Double) -> (text: String, words: [Word]) {
    let re = try! NSRegularExpression(pattern: #"<(\d+):(\d+(?:\.\d+)?)>"#)
    let ns = s as NSString
    let ms = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
    guard !ms.isEmpty else { return (s, []) }
    var segs = [(lineTime, ns.substring(to: ms[0].range.location))]
    for (i, m) in ms.enumerated() {
        let end = i + 1 < ms.count ? ms[i + 1].range.location : ns.length
        let t = Double(ns.substring(with: m.range(at: 1)))! * 60 + Double(ns.substring(with: m.range(at: 2)))!
        segs.append((t, ns.substring(with: NSRange(location: m.range.upperBound, length: end - m.range.upperBound))))
    }
    var words = segs.filter { !$0.1.trimmingCharacters(in: .whitespaces).isEmpty }.map { Word(time: $0.0, text: $0.1) }
    // A closing tag with no text after it ("…world<00:12.00>") is when the last word ends.
    if let last = segs.last, last.1.trimmingCharacters(in: .whitespaces).isEmpty, segs.count > 1, !words.isEmpty {
        words[words.count - 1].end = last.0
    }
    let text = words.map(\.text).joined().replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    return (text.trimmingCharacters(in: .whitespaces), words)
}

func parseLRC(_ s: String) -> [Line] {
    let re = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:[.:]\d+)?)\]"#)
    var out: [(Double, String, [Word])] = []
    for raw in s.components(separatedBy: .newlines) {
        let ns = raw as NSString
        let ms = re.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        guard let last = ms.last else { continue }
        let text = ns.substring(from: last.range.upperBound).trimmingCharacters(in: .whitespaces)
        for m in ms {
            let min = Double(ns.substring(with: m.range(at: 1)))!
            let sec = Double(ns.substring(with: m.range(at: 2)).replacingOccurrences(of: ":", with: "."))!
            let (plain, words) = parseWords(text, lineTime: min * 60 + sec)
            out.append((min * 60 + sec, plain, words))
        }
    }
    return out.sorted { $0.0 < $1.0 }.enumerated().map { Line(id: $0.offset, time: $0.element.0, text: $0.element.1, words: $0.element.2) }
}

/// Strip "(Official Video)", "[Lyrics]", "feat. X", "- Remastered 2011" noise for searching.
func clean(_ s: String) -> String {
    var t = s
    for p in [#"\s*[\(\[][^\)\]]*(official|video|audio|lyric|visuali[sz]er|hd|4k|remaster|mv|live)[^\)\]]*[\)\]]"#,
              #"\s*[\(\[]?\b(feat|ft)\.?\s.*$"#,
              #"\s+-\s+.*(remaster|version|edit|mix).*$"#] {
        t = t.replacingOccurrences(of: p, with: "", options: [.regularExpression, .caseInsensitive])
    }
    return t.trimmingCharacters(in: .whitespaces)
}

/// YouTube titles are usually "Artist - Song (Official Video)"; channel is a fallback artist.
func ytTrack(title: String, channel: String, album: String, duration: Double, app: String, source: String) -> Track {
    let t = clean(title)
    if let r = t.range(of: " - ") ?? t.range(of: " – ") ?? t.range(of: " — ") {
        return Track(title: clean(String(t[r.upperBound...])), artist: String(t[..<r.lowerBound]),
                     album: album, duration: duration, source: source, app: app, swappable: true)
    }
    let a = channel.replacingOccurrences(of: #"\s*-\s*Topic$|VEVO$"#, with: "", options: .regularExpression)
    return Track(title: t, artist: a, album: album, duration: duration, source: source, app: app)
}

// MARK: - Players (AppleScript)

func runAS(_ src: String) -> String? {
    var err: NSDictionary?
    return NSAppleScript(source: src)?.executeAndReturnError(&err).stringValue
}

func isRunning(_ id: String) -> Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty }

func num(_ s: String) -> Double { Double(s.replacingOccurrences(of: ",", with: ".")) ?? 0 }

/// Shuffle / repeat / volume. nil = this player doesn't support it (the button is hidden).
struct Extras: Equatable { var shuffle: Bool?; var repeatMode: String?; var volume: Double? }

// (bundle id, name, duration divisor, artwork URL expression, "shuffle, repeat, volume" expression)
let nativePlayers = [
    ("com.apple.Music", "Music", 1.0, "\"\"",
     "(shuffle enabled as text) & linefeed & (song repeat as text) & linefeed & (sound volume as text)"),
    ("com.spotify.client", "Spotify", 1000.0, "artwork url of t",
     "(shuffling as text) & linefeed & (repeating as text) & linefeed & (sound volume as text)"),
]
let chromiums = [("com.google.Chrome", "Chrome"), ("com.brave.Browser", "Brave"), ("com.microsoft.edgemac", "Edge")]

func nativeScript(_ id: String, art: String, extras: String) -> String {
    """
    tell application id "\(id)"
      try
        if player state is not playing then return ""
        set t to current track
        return (name of t) & linefeed & (artist of t) & linefeed & (album of t) & linefeed & ((duration of t) as text) & linefeed & ((player position) as text) & linefeed & (\(art)) & linefeed & \(extras)
      end try
      return ""
    end tell
    """
}

// Only answers for a YouTube tab whose video is actually playing. No double quotes/backslashes (embedded in AppleScript).
let ytInfoJS = "(()=>{const v=document.querySelector('video');if(!v||v.paused)return '';const m=navigator.mediaSession&&navigator.mediaSession.metadata;return [(m&&m.title)||document.title.replace(/ - YouTube$/,''),(m&&m.artist)||'',(m&&m.album)||'',v.duration,v.currentTime,(m&&m.artwork&&m.artwork.length)?m.artwork[m.artwork.length-1].src:'',Math.round(v.volume*100)].join(String.fromCharCode(10))})()"
/// Runs `action` (JS using `v`, the video element) in the first YouTube tab with a video, paused or not.
// ponytail: first YouTube tab wins; track the matched tab id if multiple YouTube tabs cause wrong-tab control.
func ytJS(_ action: String) -> String { "(()=>{const v=document.querySelector('video');if(!v)return '';\(action);return 'ok'})()" }

func browserScript(_ id: String, _ js: String) -> String {
    let exec = id == "com.apple.Safari" ? "do JavaScript \"\(js)\" in t" : "execute t javascript \"\(js)\""
    return """
    tell application id "\(id)"
      repeat with w in windows
        repeat with t in tabs of w
          try
            if URL of t contains "youtube.com/watch" then
              set r to \(exec)
              if r is not missing value and r is not "" then return r
            end if
          end try
        end repeat
      end repeat
      return ""
    end tell
    """
}

/// Returns the currently *playing* track and its position, or nil if nothing is playing.
func detect() -> (Track, Double, Extras)? {
    for (id, name, durScale, art, extras) in nativePlayers where isRunning(id) {
        guard let r = runAS(nativeScript(id, art: art, extras: extras)), !r.isEmpty else { continue }
        let f = r.components(separatedBy: "\n")
        guard f.count >= 9 else { continue }
        let rep = f[7] == "true" ? "all" : f[7] == "false" ? "off" : f[7]   // Spotify's repeat is a boolean
        return (Track(title: f[0], artist: f[1], album: f[2], duration: num(f[3]) / durScale, source: name, app: id, artURL: f[5]),
                num(f[4]), Extras(shuffle: f[6] == "true", repeatMode: rep, volume: num(f[8])))
    }
    for (id, name) in chromiums + [("com.apple.Safari", "Safari")] where isRunning(id) {
        guard let r = runAS(browserScript(id, ytInfoJS)), !r.isEmpty else { continue }
        let f = r.components(separatedBy: "\n")
        guard f.count >= 7 else { continue }
        var t = ytTrack(title: f[0], channel: f[1], album: f[2], duration: num(f[3]), app: id, source: "YouTube · \(name)")
        t.artURL = f[5]
        return (t, num(f[4]), Extras(volume: num(f[6])))
    }
    return nil
}

enum Cmd { case playPause, next, previous, seek(Double), shuffle(Bool), repeatMode(String), volume(Int) }

func commandScript(_ app: String, _ c: Cmd) -> String {
    if nativePlayers.contains(where: { $0.0 == app }) {
        let music = app == "com.apple.Music"
        let verb: String
        switch c {
        case .playPause: verb = "playpause"
        case .next: verb = "next track"
        case .previous: verb = "previous track"
        case .seek(let t): verb = "set player position to \(t)"
        case .shuffle(let b): verb = music ? "set shuffle enabled to \(b)" : "set shuffling to \(b)"
        case .repeatMode(let r): verb = music ? "set song repeat to \(r)" : "set repeating to \(r != "off")"
        case .volume(let v): verb = "set sound volume to \(v)"
        }
        return "tell application id \"\(app)\" to \(verb)"
    }
    let js: String   // YouTube buttons: .ytp-* on youtube.com, plain class names on music.youtube.com
    switch c {
    case .playPause: js = "v.paused?v.play():v.pause()"
    case .next: js = "const b=document.querySelector('.ytp-next-button,.next-button');if(b)b.click()"
    case .previous: js = "const b=document.querySelector('.previous-button,.ytp-prev-button');if(b)b.click();else v.currentTime=0"
    case .seek(let t): js = "v.currentTime=\(t)"
    case .volume(let v): js = "v.volume=\(Double(v) / 100)"
    case .shuffle, .repeatMode: js = "0"   // not supported on YouTube; buttons are hidden
    }
    return browserScript(app, ytJS(js))
}

/// Accent color for an album: the art's average color, kept light and soft so it reads on the dark blurred background.
/// Returns hue/saturation/brightness; grey art gives near-white.
func artTintHSB(_ img: NSImage) -> (h: CGFloat, s: CGFloat, b: CGFloat)? {
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let ci = CIImage(cgImage: cg)
    guard let out = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: ci.extent)])?.outputImage
    else { return nil }
    var px = [UInt8](repeating: 0, count: 4)
    CIContext().render(out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
    let c = NSColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0
    c.getHue(&h, saturation: &s, brightness: &b, alpha: nil)
    return (h, min(s * 1.3, 0.55), 0.92)
}

/// Sharpest version first. YouTube hands over its 320×180 `hqdefault` thumbnail (≈180px once cropped square);
/// `maxresdefault` is 1280×720 but not every video has one, so the original stays as the fallback.
func artCandidates(_ u: String) -> [String] {
    guard u.contains("i.ytimg.com/vi/"), let r = u.range(of: #"/vi/[^/]+/"#, options: .regularExpression) else { return [u] }
    return ["https://i.ytimg.com" + u[r] + "maxresdefault.jpg", u]
}

/// Download an image; nil on any error status (a missing maxresdefault is a 404 with a placeholder image).
func fetchImage(_ u: String) async -> NSImage? {
    guard let url = URL(string: u), let (d, resp) = try? await URLSession.shared.data(from: url),
          (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return NSImage(data: d)
}

/// Album art URL via the public iTunes Search API (no key) when the player doesn't give one.
/// Its search is picky ("Gorillaz 19-2000" finds nothing, "19-2000" alone does), so try a few phrasings and take
/// the first result by the right artist.
func itunesArt(_ t: Track) async -> String? {
    struct R: Decodable { struct I: Decodable { let artistName: String?; let artworkUrl100: String? }; let results: [I] }
    let title = clean(t.title), noPunct = title.replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
    for term in Array(NSOrderedSet(array: ["\(t.artist) \(title)", "\(t.artist) \(t.album) \(title)", "\(t.artist) \(noPunct)", title])) as! [String] {
        var c = URLComponents(string: "https://itunes.apple.com/search")!
        c.queryItems = [.init(name: "term", value: term), .init(name: "entity", value: "song"), .init(name: "limit", value: "10")]
        guard let (d, _) = try? await URLSession.shared.data(from: c.url!),
              let rs = (try? JSONDecoder().decode(R.self, from: d))?.results,
              let u = rs.first(where: { sameName($0.artistName ?? "", t.artist) })?.artworkUrl100 else { continue }
        return u.replacingOccurrences(of: "100x100bb", with: "1200x1200bb")   // full screen shows art ~840px wide
    }
    return nil
}

// MARK: - Lyrics (LRCLIB)

/// Index of the line showing at player `position`; a positive offset shows lyrics later. -1 = before the first line.
func activeLine(_ lines: [Line], position: Double, offset: Double) -> Int {
    lines.lastIndex { $0.time + offset <= position } ?? -1
}

struct LR: Codable {
    var id: Int? = nil; var trackName: String? = nil; var artistName: String? = nil
    let duration: Double?; let syncedLyrics: String?; let plainLyrics: String?
    var hasWordSync: Bool? = nil
    var lyricsfile: String? = nil   // LRCLIB's word-synced lyrics (YAML), when hasWordSync
    /// Word-synced lines when there are any, else the plain synced lyrics.
    var lines: [Line] {
        if let f = lyricsfile, case let l = parseLyricsfile(f), l.contains(where: { !$0.words.isEmpty }) { return l }
        return syncedLyrics.map(parseLRC) ?? []
    }
}

/// LRCLIB's "lyricsfile": YAML with `lines:`, each `- text:` / `start_ms:` and an optional `words:` list of
/// `- text:` / `start_ms:`. Only that shape is read; anything else in the file is skipped.
func parseLyricsfile(_ s: String) -> [Line] {
    func unquote(_ v: Substring) -> String {
        let v = v.trimmingCharacters(in: .whitespaces)
        if v.count >= 2, v.first == "'", v.last == "'" { return String(v.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'") }
        if v.count >= 2, v.first == "\"", v.last == "\"",
           let d = try? JSONSerialization.jsonObject(with: Data(v.utf8), options: .fragmentsAllowed) as? String { return d }
        return v
    }
    var out: [(time: Double, text: String, words: [Word])] = []
    var inLines = false, lineIndent = -1, word: (time: Double, text: String, end: Double?)?, lineEnd: [Double?] = []
    func flushWord() { if let w = word, !out.isEmpty { out[out.count - 1].words.append(Word(time: w.time, text: w.text, end: w.end)) }; word = nil }
    for raw in s.components(separatedBy: .newlines) {
        let indent = raw.prefix { $0 == " " }.count
        var t = raw.dropFirst(indent)
        if indent == 0 && !t.hasPrefix("- ") { inLines = t.hasPrefix("lines:"); continue }
        guard inLines, !t.isEmpty else { continue }
        let dash = t.hasPrefix("- ")
        if dash { t = t.dropFirst(2) }
        if lineIndent < 0, dash { lineIndent = indent }
        guard let c = t.firstIndex(of: ":") else { continue }
        let key = t[..<c], val = t[t.index(after: c)...]
        // "- " items: lines at lineIndent, words deeper. Keys: a line's at lineIndent+2, a word's deeper still.
        let isWord = dash ? indent > lineIndent : indent > lineIndent + 2
        if dash { flushWord(); if isWord { word = (0, "", nil) } else { out.append((0, "", [])); lineEnd.append(nil) } }
        guard !out.isEmpty else { continue }
        switch key {
        case "text": if isWord { word?.text = unquote(val) } else { out[out.count - 1].text = unquote(val) }
        case "start_ms":
            let ms = (Double(val.trimmingCharacters(in: .whitespaces)) ?? 0) / 1000
            if isWord { word?.time = ms } else { out[out.count - 1].time = ms }
        case "end_ms":
            let ms = (Double(val.trimmingCharacters(in: .whitespaces)) ?? 0) / 1000
            if isWord { word?.end = ms } else { lineEnd[out.count - 1] = ms }
        default: break
        }
    }
    flushWord()
    for i in out.indices where !out[i].words.isEmpty && out[i].words[out[i].words.count - 1].end == nil {
        out[i].words[out[i].words.count - 1].end = lineEnd[i]
    }
    return out.enumerated().map { Line(id: $0.offset, time: $0.element.time, text: $0.element.text, words: $0.element.words) }
}

/// Found lyrics saved to disk (Settings → Offline), one JSON file per song, so replays load instantly and offline.
enum DiskCache {
    static var on: Bool { UserDefaults.standard.object(forKey: "offlineCache") as? Bool ?? true }
    static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Lyrics/Cache", isDirectory: true)
    static func url(_ key: String) -> URL {
        dir.appendingPathComponent(SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".json")
    }
    static func get(_ key: String) -> LR? {
        guard on, let d = try? Data(contentsOf: url(key)) else { return nil }
        return try? JSONDecoder().decode(LR.self, from: d)
    }
    static func put(_ key: String, _ r: LR) {
        guard on, let d = try? JSONEncoder().encode(r) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? d.write(to: url(key), options: .atomic)
    }
    static func stats() -> (songs: Int, bytes: Int) {
        let fs = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return (fs.count, fs.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) })
    }
    static func clear() { try? FileManager.default.removeItem(at: dir) }
}

func lrclib(_ path: String, _ q: [String: String]) async -> Data? {
    var c = URLComponents(string: "https://lrclib.net/api/" + path)!
    c.queryItems = q.map { URLQueryItem(name: $0.key, value: $0.value) }
    var req = URLRequest(url: c.url!)
    req.setValue("LyricsSync/1.0", forHTTPHeaderField: "User-Agent")
    guard let (d, resp) = try? await URLSession.shared.data(for: req),
          (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return d
}

func fetchLyrics(_ t: Track) async -> LR? {
    var q = ["track_name": t.title, "artist_name": t.artist]
    if !t.album.isEmpty { q["album_name"] = t.album }
    if t.duration > 0 { q["duration"] = String(Int(t.duration.rounded())) }
    // LRCLIB remembers a miss for an exact query for a while: a song looked up while you were syncing it keeps
    // answering "not found" at its duration after you publish (seen: 157 → 404, 156/158 → 200). Asking again
    // without the duration (still exact title/artist/album) gets past that.
    var exact = [q]
    if q["duration"] != nil { var n = q; n["duration"] = nil; exact.append(n) }
    var hit: LR?
    for q in exact where hit == nil {
        if let d = await lrclib("get", q), let r = try? JSONDecoder().decode(LR.self, from: d), r.syncedLyrics != nil { hit = r }
    }
    let diff = { (r: LR) in abs((r.duration ?? 0) - t.duration) }
    let searches = [["track_name": clean(t.title), "artist_name": t.artist], ["q": "\(t.artist) \(clean(t.title))"]]
    // The exact album's copy may only be line-synced while another release of the same recording is word-synced
    // (seen: "Meddle (2016 Remaster)" vs "Meddle [1985, …]"). Same length within 2s → take the word-synced one.
    if let h = hit {
        guard h.hasWordSync != true else { return h }
        guard let d = await lrclib("search", searches[0]), let rs = try? JSONDecoder().decode([LR].self, from: d) else { return h }
        return rs.filter { $0.hasWordSync == true && $0.syncedLyrics != nil && diff($0) <= 2 }.min { diff($0) < diff($1) } ?? h
    }

    var plainHit: LR?
    for q in searches {
        guard let d = await lrclib("search", q), let rs = try? JSONDecoder().decode([LR].self, from: d) else { continue }
        let synced = rs.filter { $0.syncedLyrics != nil }
        if let best = synced.filter({ $0.hasWordSync == true && diff($0) <= 2 }).min(by: { diff($0) < diff($1) })
            ?? synced.min(by: { diff($0) < diff($1) }) { return best }
        plainHit = plainHit ?? rs.first { $0.plainLyrics != nil }
    }
    return plainHit
}

// MARK: - Model

@MainActor final class Model: ObservableObject {
    @Published var track: Track?
    @Published var lines: [Line] = []
    @Published var plain: String?
    var sourcePlain: String?   // LRCLIB's plain lyrics even when synced ones are shown; seeds the editor
    @Published var status = "Play something in Music, Spotify or YouTube…"
    @Published var current = -1
    @Published private(set) var offset = 0.0   // this song's offset, + = lyrics later; saved per song
    /// Settings → offset for every song (Bluetooth/AirPods delay). Editor stamps exclude it: it's this Mac, not the song.
    var global: Double { UserDefaults.standard.double(forKey: "globalOffset") }
    @Published var art: NSImage?
    @Published var bgArt: NSImage?
    @Published var bgPrev: NSImage?   // full-screen background: kept until the next art arrives, so it blends song to song
    @Published var artTint: Color?   // sliders in the wide layout match the album
    @Published private(set) var playing = false
    @Published var extras = Extras()

    private var basePos = 0.0, baseAt = Date(), polling = false
    private var gen = 0   // bumped on every command; polls from before it are ignored
    // After play/pause, Music can keep reporting the old state for 0.35s+ (seen in logs). Hold the state the user
    // asked for until the player confirms it, or this deadline passes.
    private var expect: (playing: Bool, until: Date)?
    private var cache: [String: LR?] = [:]
    private var arts: [String: NSImage] = [:]   // same album = same image object, so the background doesn't redraw
    private var swaps: Set<String> = []   // keys of YouTube tracks LRCLIB knows as "Song - Artist"; shown swapped
    private var stash: (lines: [Line], plain: String?, offset: Double)?   // real lyrics, saved during a draft preview

    /// Show a draft in the main view; `endPreview` puts the real lyrics back.
    func preview(_ synced: String) {
        if stash == nil { stash = (lines, plain, offset) }
        lines = parseLRC(synced); plain = nil; offset = 0
    }

    func endPreview() {
        guard let s = stash else { return }
        (lines, plain, offset) = s; stash = nil
    }
    private let q = DispatchQueue(label: "poll")   // all AppleScript runs on this one thread

    init() {
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    }

    var position: Double { playing ? basePos + Date().timeIntervalSince(baseAt) : basePos }

    func poll() {
        guard !polling else { return }
        polling = true
        let g = gen
        q.async {
            let r = detect()
            DispatchQueue.main.async { self.apply(r, gen: g) }
        }
    }

    private func apply(_ r: (Track, Double, Extras)?, gen g: Int) {
        polling = false
        guard g == gen else { return }   // started before the last command: stale, would undo the optimistic UI
        if let e = expect {
            if (r != nil) == e.playing || Date() > e.until { expect = nil } else { return }   // player hasn't caught up yet
        }
        guard case (var t, let pos, let x)? = r else {      // paused / nothing: freeze, keep lyrics on screen
            if playing { basePos = position; playing = false }
            return
        }
        basePos = pos; baseAt = Date(); playing = true
        if extras != x { extras = x }
        if swaps.contains(t.key) { t = t.swapped }
        if track?.key != t.key { track = t; load(t) }
    }

    private func load(_ t: Track) {
        lines = []; plain = nil; sourcePlain = nil; current = -1; art = nil; artTint = nil
        offset = (UserDefaults.standard.dictionary(forKey: "songOffsets") as? [String: Double])?[t.key] ?? 0
        stash = nil   // song changed mid-preview: don't restore the old song's lyrics later
        status = "Searching lyrics…"
        guard t.swappable else { loadContent(t); return }
        // "Neurotoxin - Evil" is Song - Artist; ask LRCLIB which way round it knows the song before showing it.
        Task {
            var r: [LR] = []
            if let d = await lrclib("search", ["q": "\(t.artist) \(t.title)"]) { r = (try? JSONDecoder().decode([LR].self, from: d)) ?? [] }
            guard track?.key == t.key else { return }
            if shouldSwap(r.map { ($0.trackName ?? "", $0.artistName ?? "") }, title: t.title, artist: t.artist) {
                swaps.insert(t.key); track = t.swapped
                // An offset set before the swap was saved under the old order; one saved since wins.
                if let o = (UserDefaults.standard.dictionary(forKey: "songOffsets") as? [String: Double])?[t.swapped.key] { offset = o }
                loadContent(t.swapped)
            } else { loadContent(t) }
        }
    }

    private func loadContent(_ t: Track) {
        Task {
            guard let u = t.artURL.isEmpty ? await itunesArt(t) : t.artURL else { return }
            var img = arts[u]
            for c in artCandidates(u) where img == nil { img = await fetchImage(c) }
            if let img { arts[u] = img }
            guard let img, track?.key == t.key else { return }
            art = img; if img !== bgArt { bgPrev = bgArt; bgArt = img }
            artTint = art.flatMap(artTintHSB).map { Color(hue: $0.h, saturation: $0.s, brightness: $0.b) }
        }
        Task {
            // Only hits are cached, so lyrics published mid-session show up next time the song plays.
            let mem = cache[t.key] ?? nil
            let disk = mem == nil ? DiskCache.get(t.key) : nil
            if let r = mem ?? disk { show(r, for: t) }
            guard mem == nil else { return }
            // First play this session: ask LRCLIB even if the saved copy is showing, so edits still come through.
            guard let r = await fetchLyrics(t) else { if disk == nil { show(nil, for: t) }; return }
            cache[t.key] = r; DiskCache.put(t.key, r)
            let changed = r.syncedLyrics != disk?.syncedLyrics || r.plainLyrics != disk?.plainLyrics || r.lyricsfile != disk?.lyricsfile
            if disk == nil || (changed && stash == nil) { show(r, for: t) }   // don't swap lyrics under a draft preview
        }
    }

    private func show(_ r: LR?, for t: Track) {
        guard track?.key == t.key else { return }
        lines = r?.lines ?? []
        sourcePlain = r?.plainLyrics
        plain = lines.isEmpty ? r?.plainLyrics : nil
        status = r == nil ? "No lyrics found for \(t.artist) – \(t.title)" : ""
    }

    private func tick() {
        let i = activeLine(lines, position: position, offset: offset + global)
        if i != current { current = i }
    }

    func setOffset(_ v: Double) {
        offset = (v * 100).rounded() / 100
        guard stash == nil, let k = track?.key else { return }   // a draft preview's offset isn't the song's
        var d = UserDefaults.standard.dictionary(forKey: "songOffsets") as? [String: Double] ?? [:]
        d[k] = offset == 0 ? nil : offset
        UserDefaults.standard.set(d, forKey: "songOffsets")
    }

    /// Show freshly made lyrics right away (and cache them) without waiting for LRCLIB.
    func useLyrics(key: String, synced: String, plain: String, lyricsfile: String? = nil) {
        let r = LR(duration: track?.duration, syncedLyrics: synced, plainLyrics: plain, hasWordSync: lyricsfile != nil, lyricsfile: lyricsfile)
        cache[key] = r; DiskCache.put(key, r)
        guard track?.key == key else { return }
        lines = r.lines; self.plain = nil; sourcePlain = plain; status = ""
    }

    /// off → all → one → off (Spotify has no "one", so off ↔ all).
    var nextRepeat: String {
        switch extras.repeatMode {
        case "off": return "all"
        case "all": return track?.app == "com.apple.Music" ? "one" : "off"
        default: return "off"
        }
    }

    /// Seek so that lyric time `time` lines up (accounts for the offset).
    func seekLyric(_ time: Double) { send(.seek(max(0, time + offset + global))) }

    func send(_ c: Cmd) {
        guard let app = track?.app else { return }
        gen += 1
        switch c {   // optimistic UI, the next poll corrects it
        case .seek(let t): basePos = t; baseAt = Date()
        case .playPause:
            basePos = position; baseAt = Date(); playing.toggle()
            expect = (playing, Date().addingTimeInterval(1.5))
        case .shuffle(let b): extras.shuffle = b
        case .repeatMode(let r): extras.repeatMode = r
        case .volume(let v): extras.volume = Double(v)
        default: break
        }
        q.async {
            _ = runAS(commandScript(app, c))
            DispatchQueue.main.async { self.poll() }
        }
    }
}

// MARK: - UI

struct Blur: NSViewRepresentable {
    var alpha: CGFloat = 1   // set on the view itself; SwiftUI's .opacity doesn't fade a behind-window blur
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow; v.blendingMode = .behindWindow; v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.alphaValue = alpha }
}

struct ContentView: View {
    @StateObject var m = Model()
    @AppStorage("onTop") var onTop = true
    @AppStorage("textScale") var textScale = 1.0
    @AppStorage("strip") var strip = false
    @AppStorage("edgeBlur") var edgeBlur = true
    @AppStorage("theme") var theme = "system"         // system | light | dark
    @AppStorage("windowGlass") var windowGlass = true  // frosted glass or solid
    @AppStorage("blurArea") var blurArea = 0.25
    @AppStorage("blurStrength") var blurStrength = 0.5
    @AppStorage("lineOnly") var lineOnly = false   // ignore word timing: plain line-by-line
    @State var editor: Editor?
    @State var previewing = false
    @State var centered = false   // full screen, no lyrics: player in the middle until a song has lyrics again

    var body: some View {
        GeometryReader { geo in
            // Big window / full screen: Apple Music-style art + controls on the left, lyrics on the right.
            if geo.size.width >= 900 && (editor == nil || previewing) {
                wide(geo.size)
            } else {
                compact.frame(width: geo.size.width, height: geo.size.height).background(windowBackground.ignoresSafeArea())
            }
        }
        .ignoresSafeArea(.container, edges: .top)   // use the title bar row: the buttons sit beside the traffic lights
        .frame(minWidth: 300, minHeight: 320)
        .onAppear {
            setupWindows()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { setupWindows() }   // after SwiftUI's own window setup
            if UserDefaults.standard.object(forKey: "autoUpdateCheck") as? Bool ?? true { Task { await Updater.shared.check() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in setupWindows() }
        .onChange(of: onTop) { _, _ in setupWindows() }
        .onAppear { Strip.set(strip, m); applyTheme(theme) }
        .onChange(of: theme) { _, t in applyTheme(t) }
        .onChange(of: strip) { _, on in Strip.set(on, m) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { n in
            (n.object as? NSWindow)?.level = .normal
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in setupWindows() }
    }

    // MARK: pieces shared by both layouts

    @ViewBuilder var windowBackground: some View {
        if windowGlass { Blur() } else { Color(nsColor: .windowBackgroundColor) }
    }

    /// Nothing playing / looking / not found: one centered icon, a title and a line of help instead of a bare status.
    @ViewBuilder var emptyState: some View {
        let (icon, title, detail): (String, String, String) =
            m.track == nil ? ("music.note", "Nothing playing", "Play a song in Apple Music, Spotify, or YouTube in Chrome or Safari, and its lyrics show up here.")
            : m.status.hasPrefix("No lyrics") ? ("text.badge.xmark", "No lyrics found", "Nobody has added lyrics for this song yet. You can sync them yourself and share them on LRCLIB.")
            : ("magnifyingglass", "Looking for lyrics…", "")
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: icon).font(.system(size: 30, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 72, height: 72).background(.quaternary.opacity(0.6), in: Circle())
                .symbolEffect(.pulse, isActive: m.track != nil && title.hasPrefix("Looking"))
            Text(title).font(.title3.bold())
            if !detail.isEmpty {
                Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 300).fixedSize(horizontal: false, vertical: true)
            }
            if title == "No lyrics found" && editor == nil {
                Button("Sync Lyrics…") { editor = Editor(m) }.buttonStyle(.borderedProminent).padding(.top, 4)
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    var artView: some View {
        Group {
            if let a = m.art { Image(nsImage: a).resizable().aspectRatio(contentMode: .fill) }
            else { Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary) }
        }
        .background(.quaternary)
    }

    var toolbarButtons: some View {
        HStack(spacing: 12) {
            Button {
                if editor == nil { editor = Editor(m) } else { m.endPreview(); previewing = false; editor = nil }
            } label: { Image(systemName: editor == nil ? "pencil" : "xmark") }
                .help(editor == nil ? "Sync editor: make synced lyrics for this song" : "Close editor")
                .disabled(m.track == nil)
            Button { toggleFullScreen() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                .help("Full screen")
            Button { onTop.toggle() } label: { Image(systemName: onTop ? "pin.fill" : "pin") }
                .help(onTop ? "Stay on top: on" : "Stay on top: off")
        }
        .buttonStyle(HitStyle(size: 28))
    }

    @ViewBuilder var previewBanner: some View {
        if previewing {
            HStack {
                Label("Previewing your draft", systemImage: "eye").font(.caption.bold())
                Spacer()
                Button("Back to editor") { m.endPreview(); previewing = false; editor?.resume() }
                    .buttonStyle(.borderedProminent).controlSize(.small)
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.15))
        }
    }

    /// Lyrics fade out over `h` points at the top and bottom instead of being cut off mid-line.
    func edgeFade(_ h: CGFloat) -> some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: h)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: h)
        }
    }

    @ViewBuilder func lyricsBody(size: CGFloat, vPad: CGFloat, edgeBlur: Bool = false) -> some View {
        if !m.lines.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: size * 0.6) {
                        ForEach(m.lines) { l in
                            Group {
                                if l.id == m.current && !l.words.isEmpty && !lineOnly { KaraokeText(line: l, m: m, size: size) }
                                else { Text(l.text.isEmpty ? "♪" : l.text) }
                            }
                                .font(.system(size: size, weight: .bold))
                                .foregroundStyle(l.id == m.current ? Color.primary : Color.secondary)
                                .opacity(l.id == m.current ? 1 : 0.45)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                // Full screen: lines blur more the deeper they are into the top/bottom `blurArea`; the rest stay sharp.
                                .visualEffect { [blurArea, blurStrength] c, g in
                                    guard edgeBlur, let v = g.bounds(of: .scrollView) else { return c.blur(radius: 0) }
                                    let f = CGRect(origin: .zero, size: g.size), edge = min(f.midY - v.minY, v.maxY - f.midY)
                                    return c.blur(radius: max(0, 1 - edge / (v.height * blurArea)) * size * 0.5 * blurStrength)
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { m.seekLyric(l.time) }
                                .id(l.id)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, vPad)
                    .animation(.easeOut(duration: 0.2), value: m.current)
                }
                .scrollIndicators(.never)
                .mask(edgeFade(size * 1.3))
                .onChange(of: m.current) { _, i in
                    withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(max(i, 0), anchor: .center) }
                }
            }
        } else if let p = m.plain {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Synced lyrics not available").font(.caption).foregroundStyle(.secondary)
                    Text(p).font(.system(size: size * 0.8, weight: .semibold)).textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
            .mask(edgeFade(size * 1.3))
        } else {
            emptyState
        }
    }

    // MARK: layouts

    var compact: some View {
        VStack(spacing: 0) {
            // Buttons sit in the title bar row, next to the traffic lights, so the title gets the full width.
            HStack { Spacer(); toolbarButtons }.padding(.horizontal, 10).frame(height: 32)
            if m.track != nil { HStack(spacing: 12) {
                artView.frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Marquee(text: m.track?.title ?? "Lyrics").font(.headline)
                    Marquee(text: m.track?.artist ?? "").font(.subheadline)
                    Text(m.track?.source ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 8) }

            UpdateBanner()
            previewBanner
            if let e = editor, !previewing {
                EditorView(e: e, m: m, close: { editor = nil }, preview: { m.preview(e.previewLRC); previewing = true })
            } else {
                lyricsBody(size: 22 * textScale, vPad: 200)
            }

            if m.track != nil { Controls(m: m, spaceKey: editor == nil || previewing).padding(.horizontal, 16).padding(.vertical, 10) }
        }
    }

    @ViewBuilder func wide(_ s: CGSize) -> some View {
        Group {
            if m.track == nil {   // full screen with nothing playing: just the message
                emptyState.frame(width: s.width, height: s.height)
                    .overlay(alignment: .top) { HStack { Spacer(); toolbarButtons }.padding(.horizontal, 10).frame(height: 32) }
                    .environment(\.colorScheme, .dark)
            } else { widePlaying(s) }
        }
        .background(artBackground)
    }

    func widePlaying(_ s: CGSize) -> some View {
        let side = min(s.height * 0.5, s.width * 0.3)
        let subtitle = [m.track?.artist, m.track?.album].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
        // No lyrics: the player slides to the middle, with a small note and button under it. It stays there while
        // the next song is looked up, and slides back only once a song has lyrics.
        let has = !m.lines.isEmpty || m.plain != nil
        let none = !has && m.status.hasPrefix("No lyrics")
        return HStack(spacing: 56) {
            VStack(alignment: .leading, spacing: 24) {
                artView.frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.4), radius: 30, y: 10)
                VStack(alignment: .leading, spacing: 4) {
                    Marquee(text: m.track?.title ?? "Lyrics").font(.title2.bold())
                    Marquee(text: subtitle).font(.title3).foregroundStyle(.secondary)
                }
                if m.track != nil { Controls(m: m, spaceKey: editor == nil || previewing, big: true, tint: m.artTint ?? .white) }
            }
            .overlay(alignment: .bottom) {
                if centered {
                    VStack(spacing: 8) {
                        Text(none ? "No lyrics found" : "Looking for lyrics…").font(.callout).foregroundStyle(.secondary)
                        if editor == nil { Button("Sync Lyrics…") { editor = Editor(m) }.controlSize(.small).opacity(none ? 1 : 0) }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 28)
                    .frame(height: 0, alignment: .top)   // hangs below the player without taking up height
                    .transition(.opacity)
                }
            }
            .frame(width: side)
            .frame(maxWidth: .infinity)
            if !centered {
                lyricsBody(size: 34 * textScale, vPad: s.height * 0.4, edgeBlur: edgeBlur)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
            }
        }
        .onAppear { centered = none }
        .onChange(of: none) { _, n in if n && !centered { withAnimation(.easeInOut(duration: 0.35)) { centered = true } } }
        .onChange(of: has) { _, h in if h && centered { withAnimation(.easeInOut(duration: 0.35)) { centered = false } } }
        .padding(.horizontal, 56)
        .frame(width: s.width, height: s.height)
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                HStack { Spacer(); toolbarButtons }.padding(.horizontal, 10).frame(height: 32)
                UpdateBanner()
                previewBanner
            }
        }
        .environment(\.colorScheme, .dark)
    }

    /// Apple Music-style background: the album art blown up, blurred and darkened, so the colors come from the art.
    var artBackground: some View {
        ZStack {
            Color.black
            ForEach([m.bgPrev, m.bgArt].compactMap { $0 }, id: \.self) { a in
                Image(nsImage: a).resizable().aspectRatio(contentMode: .fill)
                    .blur(radius: 90, opaque: true).saturation(1.3).opacity(0.85)
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
            Color.black.opacity(0.3)
        }
        .animation(.easeInOut(duration: 1.2), value: m.bgArt)
        .clipped()
        .ignoresSafeArea()
    }

    // MARK: window

    func toggleFullScreen() { (NSApp.keyWindow ?? NSApp.windows.first)?.toggleFullScreen(nil) }

    /// Green button = real full screen, pinned or not. Pinning only changes the window level, and the level
    /// drops to normal while in full screen (see the fullscreen notifications below).
    /// SwiftUI marks the window .fullScreenNone and strips .fullScreenPrimary during its own setup after onAppear
    /// (measured: behavior 66176 → 66048, green = zoom), so this also runs after that and on every activation.
    func setupWindows() {
        for w in NSApp.windows where w.standardWindowButton(.zoomButton) != nil {
            // Only the lyrics window (id "SwiftUI.WindowGroup<Lyrics.ContentView>-1-AppWindow-1", measured) goes
            // clear/full-screen-able. Settings just floats too when pinned, so it doesn't open hidden behind it.
            guard w.identifier?.rawValue.contains("AppWindow") == true else { w.level = onTop ? .floating : .normal; continue }
            w.level = onTop && !w.styleMask.contains(.fullScreen) ? .floating : .normal
            w.isOpaque = false
            w.backgroundColor = .clear
            w.collectionBehavior.subtract([.canJoinAllSpaces, .fullScreenAuxiliary, .fullScreenNone])   // all make green = zoom
            w.collectionBehavior.insert(.fullScreenPrimary)
        }
    }
}

/// The playing line of word-synced lyrics: sung words are bright, the word being sung fades in.
struct KaraokeText: View {
    let line: Line
    @ObservedObject var m: Model
    let size: CGFloat          // font size: sets the gap between words and how far a sung word lifts
    var singleLine = false     // floating strip: one row (the strip shrinks the font to fit) instead of wrapping

    /// When word i stops: its own end time, else the next word's start; the last word without one gets 0.6s.
    func end(_ i: Int) -> Double {
        let w = line.words[i]
        return w.end ?? (i + 1 < line.words.count ? line.words[i + 1].time : w.time + 0.6)
    }
    /// 0…1 through word i.
    func progress(_ i: Int, at pos: Double) -> Double {
        let w = line.words[i]
        return min(max((pos - w.time) / max(end(i) - w.time, 0.05), 0), 1)
    }

    var body: some View {
        TimelineView(.animation) { _ in
            let pos = m.position - m.offset - m.global
            let words = ForEach(line.words.indices, id: \.self) { i in
                let t = line.words[i].text
                let up = min(max((pos - line.words[i].time) / 0.9, 0), 1)   // rises over 0.9s however short the word
                KaraokeWord(text: t.trimmingCharacters(in: .whitespaces), p: progress(i, at: pos),
                            held: isHeld(text: t, seconds: end(i) - line.words[i].time), size: size,
                            lift: size * 0.07 * up * up * (3 - 2 * up))   // ease in-out: gentle start and settle
                    .lineLimit(1).minimumScaleFactor(1).fixedSize()   // never shrink one word on its own (the strip's
                                                                       // shrink-to-fit is inherited and squeezed one word)
                    .padding(.trailing, t.last?.isWhitespace == true ? size * 0.26 : 0)   // pieces of one word stay joined
            }
            if singleLine { HStack(spacing: 0) { words } } else { Flow { words } }
        }
    }
}

/// Apple Music-style word: dim, with a bright copy wiped in from the left as it's sung, rising slightly.
/// A held note, worth the glow: long, and drawn out for its length (a long word sung at normal speed isn't).
func isHeld(text: String, seconds: Double) -> Bool {
    let letters = max(text.filter { $0.isLetter || $0.isNumber }.count, 1)
    return seconds >= 1.5 && seconds / Double(letters) >= 0.25
}

struct KaraokeWord: View {
    let text: String, p: Double
    var held = false, size: CGFloat = 0   // a held note (`isHeld`): glows and swells a little while it's sung
    let lift: CGFloat                     // how far up right now
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let g = held ? sin(.pi * p) : 0   // 0 → 1 → 0 across the word: glow peaks mid-hold, gone when it ends
        let edge = p * 1.25   // soft edge 25% of the word wide; fully lit at p = 1
        Text(text).foregroundStyle(Color.primary.opacity(0.35))
            .overlay {
                Text(text).foregroundStyle(Color.primary)
                    .mask(LinearGradient(stops: [.init(color: .white, location: min(max(edge - 0.25, 0), 1)),
                                                 .init(color: .clear, location: min(max(edge, 0), 1))],
                                         startPoint: .leading, endPoint: .trailing))
            }
            .scaleEffect(1 + 0.05 * g, anchor: .bottom)
            .shadow(color: (scheme == .dark ? Color.white : Color.accentColor).opacity(0.55 * g), radius: size * 0.3 * g)
            .offset(y: -lift)
    }
}

/// Left-to-right, wrapping to a new row when the next piece doesn't fit.
struct Flow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        rows(proposal.width ?? .infinity, subviews).size
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (s, p) in zip(subviews, rows(b.width, subviews).points) {
            s.place(at: CGPoint(x: b.minX + p.x, y: b.minY + p.y), proposal: .unspecified)
        }
    }
    func rows(_ maxW: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        var pts: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, w: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxW { x = 0; y += rowH; rowH = 0 }
            pts.append(CGPoint(x: x, y: y))
            x += sz.width; rowH = max(rowH, sz.height); w = max(w, x)
        }
        return (pts, CGSize(width: w, height: y + rowH))
    }
}

/// "Word synced" pill, shown while the lyrics light up word by word.
struct WordSyncBadge: View {
    var big = false
    var body: some View {
        Text("Word synced")
            .font(.system(size: big ? 12 : 10, weight: .semibold))
            .foregroundStyle(.black.opacity(0.8))
            .padding(.horizontal, big ? 9 : 6).padding(.vertical, big ? 3 : 2)
            .background(LinearGradient(colors: [Color(red: 0.99, green: 0.83, blue: 0.30),   // amber
                                                Color(red: 0.99, green: 0.55, blue: 0.55),   // coral: no muddy gray in the middle
                                                Color(red: 0.75, green: 0.52, blue: 0.99)],  // violet
                                       startPoint: .leading, endPoint: .trailing), in: Capsule())
            .help("These lyrics have timing for every word, so each word lights up as it's sung.")
    }
}

func applyTheme(_ t: String) {
    NSApp.appearance = t == "light" ? NSAppearance(named: .aqua) : t == "dark" ? NSAppearance(named: .darkAqua) : nil
}

// MARK: - Floating strip

/// One line of lyrics floating above everything, full-screen apps included. Drag it anywhere; it remembers where.
@MainActor enum Strip {
    static var panel: NSPanel?
    static let scales = 0.5...1.5
    static var scale: Double { UserDefaults.standard.object(forKey: "stripScale") as? Double ?? 1 }
    static var size: CGSize { CGSize(width: 760 * scale, height: 110 * scale) }
    /// Text and strip grow together, around the strip's center.
    static func resize() {
        guard let p = panel else { return }
        let c = NSPoint(x: p.frame.midX, y: p.frame.midY)
        p.setFrame(NSRect(x: c.x - size.width / 2, y: c.y - size.height / 2, width: size.width, height: size.height), display: true)
    }
    static func set(_ on: Bool, _ m: Model) {
        guard on else { panel?.orderOut(nil); return }
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            // Above games' own full screen: Minecraft (GLFW) puts its window at 25, the same as .statusBar (measured),
            // and the active app wins a tie.
            p.level = .popUpMenu
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false; p.hidesOnDeactivate = false
            p.contentView = DragHost(rootView: StripView(m: m))
            if !p.setFrameUsingName("strip"), let v = NSScreen.main?.visibleFrame {
                p.setFrameOrigin(NSPoint(x: v.midX - size.width / 2, y: v.minY + 40))
            }
            p.setFrameAutosaveName("strip")
            resize()   // the saved frame may be from another size
            panel = p
        }
        panel?.orderFrontRegardless()
    }
}

/// The strip never becomes the active window, so clicks must count on the first press.
final class DragHost<V: View>: NSHostingView<V> { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }

func stripTextWidth(_ t: String, _ size: CGFloat) -> CGFloat {
    (t as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .bold)]).width
}

struct StripView: View {
    @ObservedObject var m: Model
    @AppStorage("stripScale") var sc = 1.0
    @AppStorage("stripOpacity") var bg = 0.6
    @AppStorage("stripFit") var fit = false
    @AppStorage("stripBG") var bgStyle = "dark"   // none | dark | glass
    @AppStorage("stripColor") var color = "white"   // white | invert | auto
    @AppStorage("stripInvertBoost") var boost = 0.5
    @AppStorage("lineOnly") var lineOnly = false
    var invert: Bool { color != "white" && InvertBackdrop.available }   // letters drawn from the screen behind
    @State private var grab: CGPoint?   // mouse position relative to the panel's corner while dragging

    /// Wide enough for the big line and the small one under it, plus padding.
    var fitWidth: CGFloat {
        func width(_ i: Int) -> CGFloat {
            m.lines.indices.contains(i) ? stripTextWidth(m.lines[i].text.isEmpty ? "♪" : m.lines[i].text, 28 * sc) : 0
        }
        guard fit else { return 760 * sc }
        return min(760 * sc, max(width(m.current), width(m.current + 1) * 0.62, 72 * sc) + 48 * sc)
    }

    var lines: some View {
        // Lines sit in slots by distance from the playing one: −1 gone above, 0 big, 1 small below, 2 hidden below.
        // Each line keeps its identity, so when the playing line changes, the small one slides up and grows into
        // the big spot while the old one slides out the top.
        let w = 712 * sc
        return ZStack {
            ForEach(m.lines.filter { (m.current - 1)...(m.current + 2) ~= $0.id }) { l in
                let k = l.id - m.current
                // Too long for the strip: one smaller font for the whole line. (Each word shrinking on its own left
                // the first word tiny.)
                let fs = 28 * sc * min(1, w * 0.96 / max(stripTextWidth(l.text, 28 * sc), 1))   // 4% spare: word gaps differ a bit from spaces
                Group {
                    if l.words.isEmpty || lineOnly { Text(l.text.isEmpty ? "♪" : l.text) } else { KaraokeText(line: l, m: m, size: fs, singleLine: true) }
                }
                .font(.system(size: fs, weight: .bold))
                .lineLimit(1).minimumScaleFactor(0.5)
                .frame(width: w)
                .shadow(color: .black.opacity(invert ? 0 : 0.6), radius: 4)   // inverted: a shadow would invert a halo too
                .scaleEffect(k == 0 ? 1 : 0.62)
                .opacity(k == 0 ? 1 : k == 1 ? (invert ? 0.9 : 0.55) : 0)   // inverted: a faint mask = a faint inversion
                .offset(y: CGFloat([-1: -62, 0: -12, 1: 26, 2: 62][k] ?? 0) * sc)
            }
        }
        .frame(width: w, height: 86 * sc)
        .clipped()
        .animation(.easeInOut(duration: 0.45), value: m.current)
    }

    var body: some View {
        Group {
            // Inverted / auto: the letters are holes showing the screen behind them, recolored.
            if invert {
                InvertBackdrop(auto: color == "auto", boost: boost, sc: sc).frame(width: 712 * sc, height: 86 * sc).mask { lines }
            } else { lines }
        }
        .padding(.horizontal, 24 * sc).padding(.vertical, 12 * sc)
        .frame(width: 760 * sc, height: 110 * sc)
        // The backing hugs the visible lines and resizes with them. At 0 there's none at all; drag by the text then.
        .background {
            let shape = RoundedRectangle(cornerRadius: 18 * sc)
            let a = m.lines.isEmpty || bgStyle == "none" ? 0 : bg
            Group {
                if a == 0 { Color.clear } else if bgStyle == "glass" { Blur(alpha: a).clipShape(shape) } else { shape.fill(.black.opacity(a)) }
            }
            .frame(width: fitWidth, height: 110 * sc)
            .animation(.easeInOut(duration: 0.45), value: fitWidth)
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1).onChanged { _ in
            guard let p = Strip.panel else { return }
            let mouse = NSEvent.mouseLocation
            if grab == nil { grab = CGPoint(x: mouse.x - p.frame.minX, y: mouse.y - p.frame.minY) }
            if let g = grab { p.setFrameOrigin(NSPoint(x: mouse.x - g.x, y: mouse.y - g.y)) }
        }.onEnded { _ in grab = nil })
        .environment(\.colorScheme, .dark)
        .onChange(of: sc) { _, _ in Strip.resize() }
        .contextMenu {
            Button("Bigger") { sc = min(sc + 0.1, Strip.scales.upperBound) }.disabled(sc >= Strip.scales.upperBound)
            Button("Smaller") { sc = max(sc - 0.1, Strip.scales.lowerBound) }.disabled(sc <= Strip.scales.lowerBound)
            Divider()
            Button("Hide Floating Lyrics") { UserDefaults.standard.set(false, forKey: "strip") }
        }
    }
}

/// Experimental: shows what's behind the window, color-inverted. Built on CABackdropLayer, the private layer behind
/// NSVisualEffectView's blur, with an invert filter instead of a blur. Not public API, so it may stop working in a
/// future macOS; `available` is false (and the strip falls back to plain text) if the classes are gone.
struct InvertBackdrop: NSViewRepresentable {
    var auto = false    // black or white, whichever reads best over the (blurred) background
    var boost: Double   // 0 = plain invert; toward 1 = more contrast, less color, so grays don't invert to gray
    var sc = 1.0
    static let backdrop = NSClassFromString("CABackdropLayer") as? CALayer.Type
    static let filter = NSClassFromString("CAFilter") as? NSObject.Type
    static var available: Bool { backdrop != nil && filter != nil }

    func makeNSView(context: Context) -> NSView {
        let v = NSView(); v.wantsLayer = true
        guard let B = Self.backdrop else { return v }
        let l = B.init()
        l.setValue(true, forKey: "windowServerAware")   // sample other apps' windows, like a behind-window blur
        l.frame = v.bounds; l.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(l)
        apply(l)
        return v
    }
    func updateNSView(_ v: NSView, context: Context) { if let l = v.layer?.sublayers?.first { apply(l) } }

    static func make(_ type: String) -> NSObject? {
        filter?.perform(NSSelectorFromString("filterWithType:"), with: type)?.takeUnretainedValue() as? NSObject
    }

    /// Invert, then a color matrix: blend toward gray by `boost` and stretch contrast around the middle, so a
    /// mid-gray background (which inverts to mid-gray) gets text pushed clearly darker or lighter than it.
    /// If the matrix filter isn't accepted, it's just the plain invert.
    func apply(_ l: CALayer) {
        // Auto: blur first so the choice follows the area's average brightness (letters don't flicker between
        // black and white over busy backgrounds), then dark background → white, light → black.
        if auto, let blur = Self.make("gaussianBlur"), let cm = Self.make("colorMatrix") {
            blur.setValue(6 * sc, forKey: "inputRadius")   // 20 left letters near a sharp light/dark edge stuck in gray
            var m = autoMatrix()
            cm.setValue(NSValue(bytes: &m, objCType: "{CAColorMatrix=ffffffffffffffffffff}"), forKey: "inputColorMatrix")
            l.filters = [blur, cm]
            return
        }
        guard let inv = Self.make("colorInvert") else { return }
        var fs: [NSObject] = [inv]
        if boost > 0, let cm = Self.make("colorMatrix") {
            fs.append(cm)
            cm.setValue(Self.matrix(boost), forKey: "inputColorMatrix")
        }
        l.filters = fs
    }

    /// CAColorMatrix: 4 rows (r, g, b, a) of 4 weights + an offset.
    static func matrix(_ boost: Double) -> NSValue {
        var m = contrastMatrix(boost)
        return NSValue(bytes: &m, objCType: "{CAColorMatrix=ffffffffffffffffffff}")
    }
}

/// Gray from brightness, flipped and stretched steeply around the middle: ≈ white over dark, black over light.
func autoMatrix(steep k: Float = 20) -> [Float] {
    let lum: [Float] = [0.2126, 0.7152, 0.0722]
    var m = [Float](repeating: 0, count: 20)
    for r in 0..<3 {
        for c in 0..<3 { m[r * 5 + c] = -k * lum[c] }
        m[r * 5 + 4] = 0.5 * k + 0.5
    }
    m[18] = 1
    return m
}

func contrastMatrix(_ boost: Double) -> [Float] {
    let s = Float(boost), k = 1 + 5 * s, lum: [Float] = [0.2126, 0.7152, 0.0722]
    var m = [Float](repeating: 0, count: 20)
    for r in 0..<3 {
        for c in 0..<3 { m[r * 5 + c] = k * ((r == c ? 1 - s : 0) + s * lum[c]) }
        m[r * 5 + 4] = 0.5 * (1 - k)
    }
    m[18] = 1   // alpha unchanged
    return m
}

/// Borderless icon button with a real click target and a hover/press highlight (bare SF Symbols are tiny to hit).
struct HitStyle: ButtonStyle {
    var size: CGFloat = 28
    func makeBody(configuration: Configuration) -> some View { HitLabel(c: configuration, size: size) }
}

struct HitLabel: View {
    let c: ButtonStyleConfiguration
    let size: CGFloat
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false
    var body: some View {
        c.label
            .frame(minWidth: size, minHeight: size)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(c.isPressed ? 0.16 : hover && enabled ? 0.08 : 0)))
            .opacity(enabled ? 1 : 0.4)
            .onHover { hover = $0 }
    }
}

/// One line of text; if it doesn't fit, it scrolls by every few seconds like Apple Music instead of ending in "…".
struct Marquee: View {
    let text: String
    @AppStorage("scrollTitles") private var scrolls = true   // Settings: off = plain "…" truncation
    @State private var textW: CGFloat = 0
    @State private var start = Date()
    let gap: CGFloat = 40, speed: CGFloat = 30, pause = 3.0

    var body: some View {
        Text(text).lineLimit(1).hidden()   // sets the height, and a width up to the available space
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                GeometryReader { g in
                    if !scrolls || textW <= g.size.width + 0.5 {
                        Text(text).lineLimit(1)
                    } else {
                        TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
                            let x = marqueeOffset(elapsed: ctx.date.timeIntervalSince(start), travel: textW + gap, speed: speed, pause: pause)
                            HStack(spacing: gap) { Text(text).fixedSize(); Text(text).fixedSize() }
                                .offset(x: x)
                                .frame(width: g.size.width, alignment: .leading)
                                .clipped()
                                .mask(HStack(spacing: 0) {
                                    // Left fade grows as the text leaves and shrinks as the copy arrives, so nothing is faded at rest.
                                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                                        .frame(width: max(0, min(12, -x, textW + gap + x)))
                                    Color.black
                                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 12)
                                })
                        }
                    }
                }
            }
            .background(Text(text).fixedSize().hidden().onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textW = $0 })
            .onChange(of: text) { _, _ in start = Date() }
    }
}

/// Marquee position: rest at 0 for `pause`, then slide left one copy's width (text + gap) and loop.
/// Constant `speed`, with a short `ramp` (seconds) of speeding up and slowing down at each end, like Apple Music.
func marqueeOffset(elapsed: Double, travel: CGFloat, speed: CGFloat, pause: Double, ramp: Double = 0.4) -> CGFloat {
    let d = Double(travel), v = Double(speed)
    let r = min(ramp, d / v)        // short slides: ramps meet in the middle
    let total = d / v + r           // each ramp covers v*r/2, i.e. loses r/2 vs constant speed
    let t = elapsed.truncatingRemainder(dividingBy: pause + total)
    guard t >= pause else { return 0 }
    let u = t - pause, w = total - u
    let x = u < r ? v * u * u / (2 * r)
          : w < r ? d - v * w * w / (2 * r)
          : v * r / 2 + v * (u - r)
    return -CGFloat(x)
}

/// Lyrics text size, as a multiple of 22pt (window) / 34pt (full screen).
let textScales = 0.7...1.6
func clampScale(_ v: Double) -> Double { (min(max(v, textScales.lowerBound), textScales.upperBound) * 10).rounded() / 10 }

enum SettingsPane: String, CaseIterable, Identifiable {
    case general = "General", lyrics = "Lyrics", floating = "Floating Lyrics", offline = "Offline"
    var id: Self { self }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .lyrics: "quote.bubble"
        case .floating: "rectangle.on.rectangle"
        case .offline: "arrow.down.circle"
        }
    }
}

/// Accent-blue SF Symbol on a pale tile.
struct IconTile: View {
    let icon: String
    var body: some View {
        Image(systemName: icon).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.accentColor)
            .frame(width: 28, height: 28).background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// A settings row: icon, title, optional explanation underneath, control on the right.
struct SettingRow<C: View>: View {
    let icon: String, title: String
    var detail: String? = nil
    @ViewBuilder var control: C
    var body: some View {
        HStack(spacing: 12) {
            IconTile(icon: icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 12)
            control
        }
    }
}

/// A labeled slider row that indents under the row it belongs to.
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var body: some View {
        LabeledContent { Slider(value: $value, in: range).frame(width: 200) } label: {
            Text(title).padding(.leading, 36)
        }
    }
}

struct SettingsView: View {
    @State private var pane: SettingsPane? = .general
    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: $pane) { p in
                Label(p.rawValue, systemImage: p.icon).tag(p)   // sidebar symbols are blue, white when selected
            }
            .navigationSplitViewColumnWidth(190)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                switch pane ?? .general {
                case .general: GeneralPane()
                case .lyrics: LyricsPane()
                case .floating: FloatingPane()
                case .offline: OfflinePane()
                }
            }
            .formStyle(.grouped)
            .navigationTitle((pane ?? .general).rawValue)
        }
        .frame(width: 700, height: 520)
    }
}

struct GeneralPane: View {
    @AppStorage("theme") private var theme = "system"
    @AppStorage("windowGlass") private var windowGlass = true
    @AppStorage("autoUpdateCheck") private var autoUpdate = true
    @AppStorage("scrollTitles") private var scrollTitles = true
    @ObservedObject private var u = Updater.shared
    var body: some View {
        Form {
            Section("Appearance") {
                SettingRow(icon: "circle.lefthalf.filled", title: "Theme",
                           detail: "Applies to Lyrics' own windows. Full screen always stays dark.") {
                    Picker("", selection: $theme) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                SettingRow(icon: "square.stack.3d.down.forward", title: "Window background",
                           detail: windowGlass ? "See-through, blurring what's behind the window." : "A plain, opaque background.") {
                    Picker("", selection: $windowGlass) {
                        Text("Frosted glass").tag(true)
                        Text("Solid").tag(false)
                    }.labelsHidden().fixedSize()
                }
            }
            Section("Updates") {
                SettingRow(icon: "arrow.triangle.2.circlepath", title: "Check for updates automatically",
                           detail: "Looks for a new version on GitHub when the app opens.") { Toggle("", isOn: $autoUpdate).labelsHidden() }
                SettingRow(icon: "info.circle", title: "Version \(u.current)",
                           detail: u.status.isEmpty ? nil : u.status) {
                    Button("Check Now") { Task { await u.check(manual: true) } }
                }
            }
            Section("Song info") {
                SettingRow(icon: "text.line.first.and.arrowtriangle.forward", title: "Scroll long song titles",
                           detail: "Titles too long for the window slide across instead of being cut off.") {
                    Toggle("", isOn: $scrollTitles).labelsHidden()
                }
            }
        }
    }
}

struct LyricsPane: View {
    @AppStorage("globalOffset") private var global = 0.0
    @AppStorage("textScale") private var textScale = 1.0
    @AppStorage("edgeBlur") private var edgeBlur = true
    @AppStorage("blurArea") private var blurArea = 0.25
    @AppStorage("blurStrength") private var blurStrength = 0.5
    @AppStorage("wordTapLag") private var wordTapLag = 0.2
    @AppStorage("lineOnly") private var lineOnly = false
    @AppStorage("wordBadge") private var wordBadge = true
    func set(_ v: Double) { global = (min(max(v, -2), 2) * 100).rounded() / 100 }

    var body: some View {
        Form {
            Section("Timing") {
                SettingRow(icon: "clock", title: "Offset for all songs",
                           detail: "+ shows lyrics later. Use it when lyrics run early on every song, like Bluetooth or AirPods delay (try +0.20). For one song, use − / + under the player; that's added on top.") {
                    HStack(spacing: 4) {
                        Button { set(global - 0.05) } label: { Image(systemName: "minus") }
                        Text(String(format: "%+.2fs", global)).monospacedDigit().frame(width: 56)
                        Button { set(global + 0.05) } label: { Image(systemName: "plus") }
                        Button("Reset") { set(0) }.disabled(global == 0)
                    }
                }
                Slider(value: Binding(get: { global }, set: { set($0) }), in: -2...2).padding(.leading, 36)
            }
            Section("Text") {
                SettingRow(icon: "textformat.size", title: "Text size in the lyrics window",
                           detail: "Also in the View menu: ⌘= bigger, ⌘− smaller, ⌘0 default.") {
                    HStack(spacing: 4) {
                        Text("\(Int((textScale * 100).rounded()))%").monospacedDigit().frame(width: 48)
                        Button("Reset") { textScale = 1 }.disabled(textScale == 1)
                    }
                }
                Slider(value: Binding(get: { textScale }, set: { textScale = clampScale($0) }), in: textScales) {
                    EmptyView()
                } minimumValueLabel: { Image(systemName: "textformat.size.smaller") } maximumValueLabel: { Image(systemName: "textformat.size.larger") }
                    .padding(.leading, 36)
            }
            Section("Word-by-word") {
                SettingRow(icon: "text.line.first.and.arrowtriangle.forward", title: "Line sync only",
                           detail: "Highlight whole lines, even when a song has word timing. Less motion.") {
                    Toggle("", isOn: $lineOnly).labelsHidden()
                }
                SettingRow(icon: "sparkles", title: "Show Word Synced badge",
                           detail: "The colored badge under the player when a song has word timing.") {
                    Toggle("", isOn: $wordBadge).labelsHidden()
                }.disabled(lineOnly)
            }
            Section("Sync editor") {
                SettingRow(icon: "hand.tap", title: "Word tap delay: \(String(format: "%.2f", wordTapLag))s",
                           detail: "Taps land a moment after you hear the word. Each word tap is moved this much earlier to make up for it. Raise it if words keep running past the next line.") {
                    Slider(value: $wordTapLag, in: 0...0.5, step: 0.05).frame(width: 200)
                }
            }
            Section("Full screen") {
                SettingRow(icon: "drop", title: "Blur lyrics near the top and bottom",
                           detail: "Lines soften as they scroll toward the edges. The lines you're about to sing stay sharp.") {
                    Toggle("", isOn: $edgeBlur).labelsHidden()
                }
                if edgeBlur {
                    SliderRow(title: "Area: \(Int((blurArea * 100).rounded()))% from each edge", value: $blurArea, range: 0.05...0.45)
                    SliderRow(title: "Strength: \(Int((blurStrength * 100).rounded()))%", value: $blurStrength, range: 0...1)
                }
            }
        }
    }
}

struct FloatingPane: View {
    @AppStorage("strip") private var strip = false
    @AppStorage("stripScale") private var stripScale = 1.0
    @AppStorage("stripColor") private var stripColor = "white"
    @AppStorage("stripInvertBoost") private var boost = 0.5
    @AppStorage("stripBG") private var bgStyle = "dark"
    @AppStorage("stripOpacity") private var bgAmount = 0.6
    @AppStorage("stripFit") private var fit = false

    var body: some View {
        Form {
            Section {
                SettingRow(icon: "rectangle.on.rectangle", title: "Show floating lyrics",
                           detail: "One line of lyrics above every app, even full-screen ones. Drag it anywhere; right-click for options. Shortcut: ⇧⌘F.") {
                    Toggle("", isOn: $strip).labelsHidden()
                }
                SettingRow(icon: "arrow.up.left.and.arrow.down.right", title: "Size: \(Int((stripScale * 100).rounded()))%",
                           detail: "Text and strip grow together.") {
                    Slider(value: $stripScale, in: Strip.scales).frame(width: 200)
                }
            }
            Section("Text color") {
                SettingRow(icon: "paintpalette", title: "Lyrics color",
                           detail: stripColor == "white" ? nil
                             : stripColor == "invert" ? "Each letter shows the screen behind it with colors flipped. Experimental."
                             : "Black over light backgrounds, white over dark ones. Experimental.") {
                    Picker("", selection: $stripColor) {
                        Text("White").tag("white")
                        Text("Inverted").tag("invert")
                        Text("Auto black or white").tag("auto")
                    }.labelsHidden().fixedSize()
                }
                if stripColor == "invert" {
                    SliderRow(title: "Readability boost: \(Int((boost * 100).rounded()))%", value: $boost, range: 0...1)
                }
            }
            Section("Background") {
                SettingRow(icon: "square.on.square", title: "Background behind the lyrics") {
                    Picker("", selection: $bgStyle) {
                        Text("None").tag("none")
                        Text("Dark").tag("dark")
                        Text("Frosted glass").tag("glass")
                    }.labelsHidden().fixedSize()
                }
                if bgStyle != "none" {
                    SliderRow(title: "Strength: \(Int((bgAmount * 100).rounded()))%", value: $bgAmount, range: 0.05...1)
                    SettingRow(icon: "arrow.left.and.right", title: "Fit to the lyrics",
                               detail: "The background is only as wide as the line, instead of the whole strip.") {
                        Toggle("", isOn: $fit).labelsHidden()
                    }
                }
            }
        }
    }
}

struct OfflinePane: View {
    @AppStorage("offlineCache") private var offline = true
    @State private var cache = DiskCache.stats()
    var body: some View {
        Form {
            Section {
                SettingRow(icon: "arrow.down.circle", title: "Save lyrics for offline use",
                           detail: "Songs you've played before load instantly, even without internet.") {
                    Toggle("", isOn: $offline).labelsHidden()
                }
                SettingRow(icon: "internaldrive", title: "Saved lyrics",
                           detail: "\(cache.songs) songs, \(ByteCountFormatter.string(fromByteCount: Int64(cache.bytes), countStyle: .file))") {
                    Button("Clear") { DiskCache.clear(); cache = DiskCache.stats() }.disabled(cache.songs == 0)
                }
            }
        }
        .onAppear { cache = DiskCache.stats() }
    }
}

struct Controls: View {
    @ObservedObject var m: Model
    var spaceKey = true                // off while the editor is open so typing spaces works
    var big = false                    // Apple Music-style: shuffle, repeat, volume, remaining time
    @AppStorage("lineOnly") var lineOnly = false
    @AppStorage("wordBadge") var wordBadge = true
    var tint: Color?                   // slider color; nil = system accent
    @State private var drag: Double?   // scrub position while dragging; seek only on release
    @State private var vol: Double?    // volume while dragging; set only on release
    @AppStorage("globalOffset") private var global = 0.0

    func scrubber(_ pos: Double, _ dur: Double) -> some View {
        Slider(value: Binding(get: { pos }, set: { drag = $0 }), in: 0...(dur.isFinite ? dur : 1)) { editing in
            if !editing, let d = drag { m.send(.seek(d)); drag = nil }
        }
        .controlSize(.small)
        .tint(tint)
    }

    /// This song's offset (remembered per song). The all-songs offset lives in Settings.
    var wordSynced: Bool { wordBadge && !lineOnly && m.lines.contains { !$0.words.isEmpty } }

    var offsetControl: some View {
        HStack(spacing: 0) {
            Button { m.setOffset(m.offset - 0.25) } label: { Image(systemName: "minus") }.help("This song's lyrics earlier")
            Text(String(format: "%+.2f", m.offset)).frame(width: 44)
                .help(global == 0 ? "Offset for this song. Right-click to reset."
                      : "This song \(String(format: "%+.2f", m.offset)) + all songs \(String(format: "%+.2f", global)) (Settings)")
                .contextMenu { Button("Reset") { m.setOffset(0) }.disabled(m.offset == 0) }
            Button { m.setOffset(m.offset + 0.25) } label: { Image(systemName: "plus") }.help("This song's lyrics later")
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        .buttonStyle(HitStyle(size: 26))
        .frame(width: 96)
    }

    var transport: some View {
        HStack(spacing: big ? 0 : 12) {
            Button { m.send(.previous) } label: { Image(systemName: "backward.fill") }
            if big { Spacer() }
            Button { m.send(.playPause) } label: {
                // Fixed frame: the play and pause symbols differ in size, which nudged the layout on every toggle.
                Image(systemName: m.playing ? "pause.fill" : "play.fill").font(big ? .system(size: 40) : .title)
                    .frame(width: big ? 48 : 32, height: big ? 48 : 32)
            }
            .keyboardShortcut(spaceKey ? KeyboardShortcut(.space, modifiers: []) : nil)
            if big { Spacer() }
            Button { m.send(.next) } label: { Image(systemName: "forward.fill") }
        }
        .font(big ? .title : .title3)
        .buttonStyle(HitStyle(size: big ? 48 : 40))
    }

    @ViewBuilder var shuffleButton: some View {
        if let s = m.extras.shuffle {
            Button { m.send(.shuffle(!s)) } label: { Image(systemName: "shuffle") }
                .foregroundStyle(s ? Color.primary : Color.secondary).opacity(s ? 1 : 0.6)
                .help(s ? "Shuffle: on" : "Shuffle: off")
        } else { Color.clear.frame(width: 48, height: 1) }
    }

    @ViewBuilder var repeatButton: some View {
        if let r = m.extras.repeatMode {
            Button { m.send(.repeatMode(m.nextRepeat)) } label: { Image(systemName: r == "one" ? "repeat.1" : "repeat") }
                .foregroundStyle(r != "off" ? Color.primary : Color.secondary).opacity(r != "off" ? 1 : 0.6)
                .help("Repeat: \(r)")
        } else { Color.clear.frame(width: 48, height: 1) }
    }

    var body: some View {
        let dur = max(m.track?.duration ?? 0, 1)
        VStack(spacing: big ? 18 : 6) {
            // Redraws only this bar twice a second instead of the whole window.
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let pos = drag ?? min(m.position, dur)
                if big {
                    VStack(spacing: 4) {
                        scrubber(pos, dur)
                        HStack { Text(fmt(pos)); Spacer(); Text("-" + fmt(max(dur - pos, 0))) }
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    HStack {
                        Text(fmt(pos)).frame(width: 40, alignment: .leading)
                        scrubber(pos, dur)
                        Text(fmt(dur)).frame(width: 40, alignment: .trailing)
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }

            if big {
                HStack(spacing: 0) {
                    shuffleButton.buttonStyle(HitStyle(size: 48)).font(.title)
                    Spacer(); transport; Spacer()
                    repeatButton.buttonStyle(HitStyle(size: 48)).font(.title)
                }
            } else {
                // Offset beside the centered buttons when there's room, otherwise on its own row underneath.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        if m.lines.isEmpty { Color.clear.frame(width: 96, height: 1) } else { offsetControl }
                        Spacer(minLength: 8); transport; Spacer(minLength: 8)
                        Group { if wordSynced { WordSyncBadge() } else { Color.clear.frame(height: 1) } }.frame(width: 96)
                    }
                    VStack(spacing: 2) {
                        transport
                        if !m.lines.isEmpty { HStack(spacing: 8) { offsetControl; if wordSynced { WordSyncBadge() } } }
                    }
                }
            }

            if big {
                if let v = m.extras.volume {
                    HStack(spacing: 10) {
                        Image(systemName: "speaker.fill")
                        Slider(value: Binding(get: { vol ?? v }, set: { vol = $0 }), in: 0...100) { editing in
                            if !editing, let x = vol { m.send(.volume(Int(x))); vol = nil }
                        }
                        .controlSize(.small)
                        .tint(tint)
                        Image(systemName: "speaker.wave.3.fill")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                if !m.lines.isEmpty { HStack(spacing: 8) { offsetControl; if wordSynced { WordSyncBadge() } } }
            }
        }
    }
}

struct LyricsApp: App {
    @AppStorage("textScale") var textScale = 1.0
    @AppStorage("strip") var strip = false

    var body: some Scene {
        WindowGroup { ContentView() }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 420, height: 620)
            .commands {
                CommandGroup(after: .appInfo) {
                    Button("Check for Updates…") { Task { await Updater.shared.check(manual: true) } }
                }
                CommandGroup(before: .toolbar) {
                    Button("Bigger Text") { textScale = clampScale(textScale + 0.1) }.keyboardShortcut("=")
                        .disabled(textScale >= textScales.upperBound)
                    Button("Smaller Text") { textScale = clampScale(textScale - 0.1) }.keyboardShortcut("-")
                        .disabled(textScale <= textScales.lowerBound)
                    Button("Default Text Size") { textScale = 1 }.keyboardShortcut("0")
                    Divider()
                    Toggle("Floating Lyrics", isOn: $strip).keyboardShortcut("f", modifiers: [.command, .shift])
                    Divider()
                }
                CommandGroup(before: .windowList) { SyncedSongsCommand(); Divider() }
            }
        Window("My Synced Songs", id: "synced") { SyncedSongsView() }
            .defaultSize(width: 420, height: 480)
        Settings { SettingsView() }
    }
}

// MARK: - Sync editor

func fmt(_ s: Double) -> String { s.isFinite ? String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) : "--:--" }

func lrcTime(_ t: Double) -> String {
    let cs = Int((max(0, t) * 100).rounded())   // round once so 59.996 → 01:00.00, not 00:60.00
    return String(format: "[%02d:%02d.%02d]", cs / 6000, cs / 100 % 60, cs % 100)
}

let sectionHeader = #"^\s*\[[^\]]*\]\s*$"#   // "[Chorus]", "[Verse 1]" from pasted lyrics

/// Lyrics text → lines to sync: drops blank lines and section headers.
func syncableLines(_ text: String) -> [String] {
    text.components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && $0.range(of: sectionHeader, options: .regularExpression) == nil }
}

/// LRCLIB proof-of-work (per LRCGET's solver): smallest decimal nonce where sha256(prefix+nonce) <= target, compared as bytes.
func solveChallenge(prefix: String, target: String) -> String? {
    var t: [UInt8] = [], i = target.startIndex
    while i < target.endIndex {
        let j = target.index(i, offsetBy: 2, limitedBy: target.endIndex) ?? target.endIndex
        guard let b = UInt8(target[i..<j], radix: 16) else { return nil }
        t.append(b); i = j
    }
    guard t.count == 32 else { return nil }
    let p = Array(prefix.utf8)
    // ponytail: single-threaded, ~5s avg at LRCLIB's usual difficulty; split nonce ranges across cores if it gets slow
    for n in 0... {
        let s = String(n)
        if !t.lexicographicallyPrecedes(SHA256.hash(data: p + Array(s.utf8))) { return s }
    }
    return nil
}

struct Msg: LocalizedError { let errorDescription: String? }

func lrclibPost(_ path: String, body: [String: Any]?, token: String?) async throws -> Data {
    var req = URLRequest(url: URL(string: "https://lrclib.net/api/" + path)!)
    req.httpMethod = "POST"
    req.setValue("LyricsSync/1.0", forHTTPHeaderField: "User-Agent")
    if let token { req.setValue(token, forHTTPHeaderField: "X-Publish-Token") }
    if let body {
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (d, resp) = try await URLSession.shared.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(code) else {
        let m = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["message"] as? String
        throw Msg(errorDescription: m ?? "HTTP \(code)")
    }
    return d
}

/// An unfinished sync, saved as you go so it survives quitting or a crash. One per song (Track.key).
/// One piece of a line in the word pass. `t` is nil until tapped; piece 0 always starts with the line.
struct WordStamp: Codable, Equatable { var text: String; var t: Double?; var end: Double? = nil }   // end: last word only

/// "Hello big world" → ["Hello ", "big ", "world"]: the pieces join back into the line, spaces included.
func wordPieces(_ line: String) -> [String] {
    let ns = line as NSString
    return (try! NSRegularExpression(pattern: #"\S+\s*"#)).matches(in: line, range: NSRange(location: 0, length: ns.length))
        .map { ns.substring(with: $0.range) }
}

func lyricsfileYAML(title: String, artist: String, album: String, duration: Double,
                    lines: [(text: String, start: Double, words: [(start: Double, text: String, end: Double?)]?)], plain: String) -> String {
    func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
    func ms(_ t: Double) -> Int { max(0, Int((t * 1000).rounded())) }
    var y = "version: '1.0'\nmetadata:\n  title: \(q(title))\n  artist: \(q(artist))\n"
    if !album.isEmpty { y += "  album: \(q(album))\n" }
    if duration > 0 { y += "  duration_ms: \(ms(duration))\n" }
    y += "lines:\n"
    for l in lines {
        y += "  - text: \(q(l.text))\n    start_ms: \(ms(l.start))\n"
        if let e = l.words?.last?.end { y += "    end_ms: \(ms(e))\n" }   // a held last word: when the line stops
        if let w = l.words, !w.isEmpty {
            y += "    words:\n" + w.map {
                "      - text: \(q($0.text))\n        start_ms: \(ms($0.start))\n" + ($0.end.map { "        end_ms: \(ms($0))\n" } ?? "")
            }.joined()
        }
    }
    let p = plain.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
    if p.contains(where: { !$0.isEmpty }) { y += "plain: |\n" + p.map { $0.isEmpty ? "\n" : "  \($0)\n" }.joined() }
    return y
}

struct Draft: Codable, Equatable {
    var phase: Editor.Phase
    var text: String
    var lines: [String]
    var stamps: [Double]
    var words: [[WordStamp]]? = nil   // word pass, per line (absent in older drafts)
    var title, artist, album: String
    var saved = Date()
}

/// Drafts older than 30 days are dropped.
func freshDrafts(_ d: [String: Draft], now: Date = Date()) -> [String: Draft] {
    d.filter { now.timeIntervalSince($0.value.saved) < 30 * 86400 }
}

enum Drafts {
    static let key = "editorDrafts"
    static func all() -> [String: Draft] {
        let d = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Draft].self, from: $0) }
        return freshDrafts(d ?? [:])
    }
    static func set(_ k: String, _ d: Draft?) {
        var a = all(); a[k] = d
        UserDefaults.standard.set(try? JSONEncoder().encode(a), forKey: key)
    }
}

@MainActor final class Editor: ObservableObject {
    enum Phase: String, Codable { case text, sync, review, words }
    struct WordCursor: Equatable { var line: Int, word: Int }
    @Published var phase = Phase.text
    @Published var text = ""
    @Published var lines: [String] = []
    @Published var stamps: [Double] = []   // stamps[i] = start time of lines[i]; count = lines synced so far
    @Published var words: [[WordStamp]] = []   // optional word timing per line; may be shorter than `lines`
    @Published var wcur: WordCursor?           // the word to tap next in the word pass
    @Published var wordOnly = false            // word pass for one line, from review
    @Published var fixing: Int?            // re-stamping one line from review
    @Published var selected: Int?          // last nudged line in review; ←/→ nudge it (else the playing line)
    var focusLine: Int?                    // last line worked on; Review scrolls back to it when it reopens
    @Published var title = ""
    @Published var artist = ""
    @Published var album = ""
    @Published var restored: Date?         // opened from a saved draft (shows a banner with Discard)
    @Published var status = ""
    @Published var busy = false
    @Published var published = false
    let track: Track                       // frozen: the song this sync belongs to
    let m: Model

    private var fresh: Draft!              // the state the editor opened in; a draft equal to it isn't kept
    private var autosave: AnyCancellable?

    init(_ m: Model) {
        self.m = m
        track = m.track!
        seed()
        fresh = snapshot
        if let d = Drafts.all()[track.key] { use(d); restored = d.saved }
        autosave = objectWillChange.debounce(for: .seconds(0.5), scheduler: RunLoop.main).sink { [weak self] _ in self?.saveDraft() }
    }

    private func seed() {
        title = track.title; artist = track.artist; album = track.album
        phase = .text; lines = []; stamps = []; words = []; fixing = nil; selected = nil
        guard !m.lines.isEmpty else { text = m.plain ?? ""; return }
        // Song already has synced lyrics: open in review with its timings (plus any −/+ shift the player had),
        // so you can tweak lines instead of resyncing. "Start over" still resyncs from scratch.
        let loaded = m.lines.map { $0.text.isEmpty ? note : $0.text }
        text = m.sourcePlain ?? loaded.filter { $0 != note }.joined(separator: "\n")
        lines = loaded
        stamps = m.lines.map { max(0, $0.time + m.offset) }
        words = m.lines.map { l in l.words.map { WordStamp(text: $0.text, t: max(0, $0.time + m.offset), end: $0.end.map { max(0, $0 + m.offset) }) } }
        phase = .review
    }

    var snapshot: Draft {
        Draft(phase: phase == .words ? .review : phase, text: text, lines: lines, stamps: stamps,
              words: words.contains { !$0.isEmpty } ? words : nil, title: title, artist: artist, album: album)
    }

    private func use(_ d: Draft) {
        (phase, text, lines, stamps, title, artist, album) = (d.phase, d.text, d.lines, d.stamps, d.title, d.artist, d.album)
        words = d.words ?? []
        if phase == .words { phase = .review }
    }

    private func saveDraft() {
        guard !published else { return }
        var d = snapshot; d.saved = fresh.saved
        Drafts.set(track.key, d == fresh ? nil : snapshot)
    }

    /// An .lrc opens in review with its timings; a file without timestamps goes into the lyrics box.
    func open(_ url: URL) {
        guard let s = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else {
            status = "Couldn't read \(url.lastPathComponent)"; return
        }
        fixing = nil; selected = nil; published = false; status = ""
        let l = parseLRC(s)
        guard !l.isEmpty else { text = s; lines = []; stamps = []; words = []; phase = .text; return }
        lines = l.map { $0.text.isEmpty ? note : $0.text }
        stamps = l.map { max(0, $0.time) }
        words = l.map { $0.words.map { WordStamp(text: $0.text, t: max(0, $0.time), end: $0.end) } }
        text = lines.filter { $0 != note }.joined(separator: "\n")
        if album.isEmpty, let a = lrcTag("al", in: s) { album = a }
        phase = .review
    }

    func discardDraft() { Drafts.set(track.key, nil); restored = nil; status = ""; seed() }

    var idx: Int { fixing ?? stamps.count }
    var playingLine: Int { stamps.lastIndex { $0 <= m.position - m.global } ?? -1 }
    var songChanged: Bool { m.track?.key != track.key }
    var done: Bool { fixing == nil && stamps.count == lines.count }
    // ♪ lines become empty timestamped lines: the standard LRC "vocals stop here" marker.
    var lrc: String { zip(lines, stamps).map { lrcTime($1) + " " + ($0 == note ? "" : $0) }.joined(separator: "\n") }
    var plainText: String {
        text.components(separatedBy: .newlines)
            .filter { $0.range(of: sectionHeader, options: .regularExpression) == nil && $0.trimmingCharacters(in: .whitespaces) != note }
            .joined(separator: "\n")
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func start() {
        lines = syncableLines(text); stamps = []; words = []; fixing = nil; selected = nil; published = false; status = ""
        phase = .sync
        m.send(.seek(0))
        if !m.playing { m.send(.playPause) }
    }

    func tap() {
        guard !songChanged, idx < lines.count else { return }
        let t = m.position - m.global   // you tap when you hear it, which is `global` after the player's position
        if let f = fixing { shiftWords(f, by: t - stamps[f]); stamps[f] = t; fixing = nil; phase = done ? .review : .sync; return }
        stamps.append(t)
    }

    /// Vocals just stopped: stamp a ♪ break now, before the next line.
    func instrumental() {
        guard !songChanged, fixing == nil else { return }
        lines.insert(note, at: stamps.count); wordsInsert(stamps.count)
        stamps.append(m.position - m.global)
    }

    /// Unstamp the last line and rewind to just before the line before it, so you can tap again.
    /// A ♪ break is removed entirely (the ♪ button adds it back).
    func undo() {
        guard fixing == nil, !stamps.isEmpty else { return }
        stamps.removeLast()
        if lines[stamps.count] == note { lines.remove(at: stamps.count); wordsRemove(stamps.count) }
        m.send(.seek(max(0, (stamps.last ?? 0) - 1)))
    }

    /// Move one line's start and play from the new time, to hear if it lands on the first syllable.
    func nudge(_ i: Int, _ d: Double) {
        selected = i; focusLine = i
        let old = stamps[i]
        stamps[i] = max(0, stamps[i] + d)
        shiftWords(i, by: stamps[i] - old)   // the line's words move with it
        m.send(.seek(stamps[i]))
        if !m.playing { m.send(.playPause) }
    }

    /// Move only line i's words (not its start), and play from just before them to hear the result.
    func nudgeWords(_ i: Int, _ d: Double) {
        guard i < words.count, words[i].count > 1 || words[i].first?.end != nil else { return }
        selected = i; focusLine = i
        for j in words[i].indices {
            if j > 0 { words[i][j].t = words[i][j].t.map { max(stamps[i], $0 + d) } }
            words[i][j].end = words[i][j].end.map { max(stamps[i], $0 + d) }
        }
        m.send(.seek(max(0, stamps[i] - 0.5)))
        if !m.playing { m.send(.playPause) }
    }

    /// Line i's words carry on past the next line's start, so they'd be cut off (late taps in fast parts).
    func wordsOverrun(_ i: Int) -> Bool {
        guard i + 1 < stamps.count, let w = timedWords(i) else { return false }
        return (w.last?.start ?? 0) > stamps[i + 1] + 0.02
    }

    /// Back from a mid-sync preview: rewind to just before the last tapped line so tapping can continue.
    func resume() {
        guard phase == .sync, fixing == nil, !done else { return }
        m.send(.seek(max(0, (stamps.last ?? 0) - 1)))
    }

    func fix(_ i: Int) { focusLine = i; fixing = i; phase = .sync; m.send(.seek(max(0, stamps[i] - 3))) }
    func back() { if fixing != nil { fixing = nil; phase = done ? .review : .sync } else { phase = .text } }

    // Line fixes mid-sync. Each one also updates `text` so the plain lyrics stay in step.
    private func textLine(_ i: Int) -> Int? {
        guard lines[i] != note else { return nil }   // live ♪ breaks aren't in the text
        return nthLine(in: text, equalTo: lines[i], occurrence: lines[..<i].filter { $0 == lines[i] }.count)
    }

    private func editText(_ f: (inout [String]) -> Void) {
        var tl = text.components(separatedBy: "\n"); f(&tl); text = tl.joined(separator: "\n")
    }

    func editLine(_ i: Int, to s: String) {
        let s = s.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return }
        if let j = textLine(i) { editText { $0[j] = s } }
        focusLine = i
        lines[i] = s
        if i < words.count { words[i] = [] }   // new text, new words: re-sync them
    }

    func deleteLine(_ i: Int) {
        if let j = textLine(i) { editText { $0.remove(at: j) } }
        lines.remove(at: i); wordsRemove(i); selected = nil; focusLine = max(0, i - 1)
        if i < stamps.count { stamps.remove(at: i) }
    }

    /// Insert after line i. Inside the synced part it borrows i's time, then asks you to tap its real start.
    func insertLine(after i: Int, _ s: String) {
        let s = s.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return }
        if let j = textLine(i) { editText { $0.insert(s, at: j + 1) } }
        let p = i + 1
        lines.insert(s, at: p); wordsInsert(p); selected = nil; focusLine = p
        if p < stamps.count || phase == .review { stamps.insert(stamps[i], at: p); fix(p) }
    }
    /// After syncing: a ♪ break right where playback is now, slotted in by time. Selected so ←/→ nudge it.
    func breakHere() {
        let t = m.position - m.global
        let p = stamps.firstIndex { $0 > t } ?? stamps.count
        lines.insert(note, at: p); wordsInsert(p); stamps.insert(t, at: p); selected = p; focusLine = p
    }
    /// A ♪ break after line i; you tap when the singing stops.
    func insertBreak(after i: Int) {
        let p = i + 1
        lines.insert(note, at: p); wordsInsert(p); selected = nil; focusLine = p
        if p < stamps.count || phase == .review { stamps.insert(stamps[i], at: p); fix(p) }
    }
    /// Every line's words earlier/later; line starts stay.
    func shiftAllWords(_ d: Double) {
        for i in words.indices where lineWordsDone(i) {
            for j in words[i].indices {
                if j > 0 { words[i][j].t = words[i][j].t.map { max(stamps[i], $0 + d) } }
                words[i][j].end = words[i][j].end.map { max(stamps[i], $0 + d) }
            }
        }
    }

    func shift(_ d: Double) {
        stamps = stamps.map { max(0, $0 + d) }
        for i in words.indices { shiftWords(i, by: d) }
    }

    // MARK: word pass (optional, after the lines are synced)

    private func wordsInsert(_ i: Int) { if i <= words.count { words.insert([], at: i) } }
    private func wordsRemove(_ i: Int) { if i < words.count { words.remove(at: i) } }
    private func shiftWords(_ i: Int, by d: Double) {
        guard i < words.count, d != 0 else { return }
        for j in words[i].indices {
            words[i][j].t = words[i][j].t.map { max(0, $0 + d) }
            words[i][j].end = words[i][j].end.map { max(0, $0 + d) }
        }
    }

    /// A line worth word-syncing: has lyrics and more than one word (the first word's time is the line's), or
    /// with line ends on, a single word, which may be held (it goes straight to the "end" step).
    func wordable(_ i: Int) -> Bool {
        guard lines[i] != note else { return false }
        let n = wordPieces(lines[i]).count
        return n > 1 || (n == 1 && !UserDefaults.standard.bool(forKey: "skipLineEnds"))
    }
    /// Every word timed. A one-word line has only its end to time, so it's done once that's recorded.
    func lineWordsDone(_ i: Int) -> Bool {
        guard i < words.count, !words[i].isEmpty else { return false }
        return words[i].count == 1 ? words[i][0].end != nil : words[i].dropFirst().allSatisfy { $0.t != nil }
    }
    var anyWords: Bool { lines.indices.contains { lineWordsDone($0) } }
    var allWords: Bool { let w = lines.indices.filter(wordable); return !w.isEmpty && w.allSatisfy(lineWordsDone) }

    /// The line's pieces, fresh unless it already has pieces for exactly this text (a pass left halfway).
    private func prepare(_ i: Int, fresh: Bool = false) {
        while words.count <= i { words.append([]) }
        if fresh || words[i].map(\.text).joined() != lines[i] || words[i].isEmpty {
            words[i] = wordPieces(lines[i]).map { WordStamp(text: $0, t: nil) }
        }
    }

    /// Word pass over the whole song (continuing where it left off; from the top when every line is done),
    /// or just `line`.
    func startWords(line: Int? = nil) {
        if line == nil && allWords { words = [] }
        guard let i = line ?? lines.indices.first(where: { wordable($0) && !lineWordsDone($0) }) else { return }
        wordOnly = line != nil
        focusLine = i
        prepare(i, fresh: line != nil)
        let first = words[i].indices.dropFirst().first { words[i][$0].t == nil } ?? 1   // resume a half-done line
        wcur = WordCursor(line: i, word: first)
        endReachedAt = stamps[i]
        phase = .words
        m.send(.seek(max(0, (words[i][first - 1].t ?? stamps[i]) - 2)))
        if !m.playing { m.send(.playPause) }
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    }

    /// ↩ on a word: it starts now. After the last word the cursor sits on an "end" marker: ↩ there records when the
    /// held last word stops. Not tapped, it moves on by itself when the next line starts (see `tick`).
    func wordTap() {
        guard var c = wcur, !songChanged else { return }
        // Taps land a beat after the sound (reaction time). Lines get corrected by ear when nudged; words don't, so
        // they came out ~0.2s late and the last word ran past the next line (measured: +0.05…0.22s). Take it off.
        let lag = UserDefaults.standard.object(forKey: "wordTapLag") as? Double ?? 0.2
        let now = m.position - m.global - lag
        let n = words[c.line].count
        if c.word == n && UserDefaults.standard.bool(forKey: "skipLineEnds") { nextWordLine(after: c.line); return }   // turned off mid-line
        if c.word == n {   // end marker
            // A tap in the grace period after the next line began still counts, capped at that line's start.
            // (Only when the next line starts after this last word: fast songs overlap, seen next line 88.28 < word 89.64.)
            let last = words[c.line][n - 1].t ?? stamps[c.line]
            let next = c.line + 1 < stamps.count ? stamps[c.line + 1] : .infinity
            words[c.line][n - 1].end = max(next > last ? min(now, next) : now, last)
            nextWordLine(after: c.line); return
        }
        words[c.line][c.word].t = max(stamps[c.line], now)
        c.word += 1
        if c.word == n { endReachedAt = now }
        // Line ends off (fast songs): straight on to the next line after the last word, like before.
        if c.word == n && UserDefaults.standard.bool(forKey: "skipLineEnds") { nextWordLine(after: c.line); return }
        wcur = c
    }

    private func nextWordLine(after i: Int) {
        guard !wordOnly, let n = lines.indices.first(where: { $0 > i && wordable($0) && !lineWordsDone($0) }) else {
            finishWords(); return
        }
        prepare(n)
        wcur = WordCursor(line: n, word: 1)
        if words[n].count == 1 { endReachedAt = m.position - m.global }   // one-word line: straight onto "end"
    }

    /// Waiting on the end marker and the next line started over a second ago: the last word wasn't held. Move on.
    /// (Right at its start was too soon: reaching for ↩ as the note stops often lands just after.)
    /// The grace runs from whichever is later: the next line starting, or reaching "end" (in fast songs the next
    /// line can start before this one's words are done; measured: it ended the pass mid-line).
    private var ticker: Timer?
    private var endReachedAt = 0.0
    private func tick() {
        guard phase == .words, let c = wcur, c.word == words[c.line].count, c.line + 1 < stamps.count,
              m.position - m.global >= max(stamps[c.line + 1], endReachedAt) + 1.2 else { return }
        nextWordLine(after: c.line)
    }

    /// Step back one word (into the previous line if needed) and rewind a little before it.
    func wordUndo() {
        guard var c = wcur else { return }
        if c.word > 1 { c.word -= 1 }
        else if !wordOnly, let p = lines.indices.last(where: {
            $0 < c.line && wordable($0) && (lineWordsDone($0) || ($0 < words.count && words[$0].count == 1))   // or a one-word line passed untimed
        }) {
            words[p][words[p].count - 1].end = nil
            if UserDefaults.standard.bool(forKey: "skipLineEnds") {
                c = WordCursor(line: p, word: words[p].count - 1)   // line ends off: back to that line's last word
            } else {
                wcur = WordCursor(line: p, word: words[p].count)   // back onto that line's end marker
                endReachedAt = words[p].last?.t ?? stamps[p]
                m.send(.seek(max(0, (words[p].last?.t ?? stamps[p]) - 1)))
                return
            }
        }
        else { return }
        words[c.line][c.word].t = nil; words[c.line][c.word].end = nil
        wcur = c
        m.send(.seek(max(0, (c.word > 1 ? words[c.line][c.word - 1].t ?? stamps[c.line] : stamps[c.line]) - 1)))
    }

    /// Leave this line line-synced and move on.
    func skipWordLine() {
        guard let c = wcur else { return }
        words[c.line] = []
        guard !wordOnly, let n = lines.indices.first(where: { $0 > c.line && wordable($0) && !lineWordsDone($0) }) else {
            finishWords(); return
        }
        prepare(n)
        wcur = WordCursor(line: n, word: 1)
    }

    func finishWords() {
        if let c = wcur { focusLine = c.line }
        wcur = nil; wordOnly = false; phase = .review; ticker?.invalidate(); ticker = nil }

    /// Line i's words with times, only when every word is tapped.
    func timedWords(_ i: Int) -> [(start: Double, text: String, end: Double?)]? {
        guard lineWordsDone(i) else { return nil }
        return words[i].enumerated().map { ($0.offset == 0 ? stamps[i] : $0.element.t ?? stamps[i], $0.element.text, $0.element.end) }
    }

    /// LRC with <mm:ss.xx> word tags on word-synced lines, for the preview.
    var previewLRC: String {
        zip(lines.indices, zip(lines, stamps)).map { i, ls in
            let (l, t) = ls
            guard let w = timedWords(i) else { return lrcTime(t) + " " + (l == note ? "" : l) }
            func tag(_ x: Double) -> String { "<" + lrcTime(x).dropFirst().dropLast() + ">" }
            return lrcTime(t) + " " + w.map { tag($0.start) + $0.text }.joined() + (w.last?.end.map(tag) ?? "")
        }.joined(separator: "\n")
    }

    var lyricsfile: String {
        lyricsfileYAML(title: title, artist: artist, album: album, duration: track.duration,
                       lines: zip(lines.indices, zip(lines, stamps)).map { i, ls in (ls.0 == note ? "" : ls.0, ls.1, timedWords(i)) },
                       plain: plainText)
    }

    func publish() {
        let body: [String: Any] = ["trackName": title, "artistName": artist, "albumName": album,
                                   "duration": Int(track.duration.rounded()), "plainLyrics": plainText, "syncedLyrics": lrc]
            .merging(anyWords ? ["lyricsfile": lyricsfile] : [:]) { a, _ in a }   // takes precedence on LRCLIB
        busy = true; status = "Getting challenge…"
        Task {
            defer { busy = false }
            do {
                let d = try await lrclibPost("request-challenge", body: nil, token: nil)
                guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let p = o["prefix"] as? String, let tg = o["target"] as? String else { throw Msg(errorDescription: "bad challenge") }
                status = "Solving anti-spam challenge (usually a few seconds)…"
                guard let nonce = await Task.detached(operation: { solveChallenge(prefix: p, target: tg) }).value
                else { throw Msg(errorDescription: "couldn't solve challenge") }
                status = "Publishing…"
                _ = try await lrclibPost("publish", body: body, token: "\(p):\(nonce)")
                published = true
                Drafts.set(track.key, nil)
                SyncedSongs.add(SyncedSong(title: title, artist: artist, album: album, duration: track.duration, app: track.app,
                                           artURL: track.artURL.isEmpty ? nil : track.artURL, lrc: lrc))
                status = "Published to LRCLIB ✓"
                m.useLyrics(key: track.key, synced: lrc, plain: plainText, lyricsfile: anyWords ? lyricsfile : nil)
            } catch { status = "Publish failed: \(error.localizedDescription)" }
        }
    }
}

let note = "♪"

/// Index (in `text` split by newline) of the `occurrence`-th line equal to `s` after trimming. Handles repeated chorus lines.
func nthLine(in text: String, equalTo s: String, occurrence: Int) -> Int? {
    var seen = 0
    for (j, raw) in text.components(separatedBy: "\n").enumerated() where raw.trimmingCharacters(in: .whitespaces) == s {
        if seen == occurrence { return j }
        seen += 1
    }
    return nil
}

/// Insert a ♪ line at the cursor of the focused text editor, or append if nothing is focused.
func insertNote(into text: inout String) {
    guard let tv = NSApp.keyWindow?.firstResponder as? NSTextView else {
        text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + note + "\n"; return
    }
    let r = tv.selectedRange(), s = tv.string as NSString
    let atLineStart = r.location == 0 || s.character(at: r.location - 1) == 10
    tv.insertText((atLineStart ? "" : "\n") + note + "\n", replacementRange: r)
}

struct EditorView: View {
    @ObservedObject var e: Editor
    @ObservedObject var m: Model
    var close: () -> Void
    var preview: () -> Void
    @State private var showTips = false
    @State private var editIndex: Int?      // line being edited (or inserted after)
    @State private var inserting = false
    @State private var importing = false
    @AppStorage("skipLineEnds") private var skipLineEnds = false   // word pass: no "end" step (fast songs)
    @State private var draft = ""
    @FocusState private var field: String?  // a song-info field is being typed in: arrow keys move the cursor there

    func lineMenu(_ i: Int) -> some View {
        Group {
            Button("Edit text…") { draft = e.lines[i]; inserting = false; editIndex = i }
            Button("Insert line below…") { draft = ""; inserting = true; editIndex = i }
            Button("Insert ♪ break below") { e.insertBreak(after: i) }
            if e.phase == .review && e.wordable(i) {
                Button(e.lineWordsDone(i) ? "Re-sync Words in This Line" : "Sync Words in This Line") { e.startWords(line: i) }
            }
            if e.phase == .review && e.lineWordsDone(i) {
                Button("Words 0.1s Earlier (⌥←)") { e.nudgeWords(i, -0.1) }
                Button("Words 0.1s Later (⌥→)") { e.nudgeWords(i, 0.1) }
            }
            Divider()
            Button("Delete line", role: .destructive) { e.deleteLine(i) }
        }
        .disabled(e.fixing != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let r = e.restored {
                    Label("Draft from \(r.formatted(.relative(presentation: .named)))", systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Discard") { e.discardDraft() }.controlSize(.small)
                        .help("Throw away this draft and start from the song's current lyrics")
                }
                Spacer()
                Button { showTips.toggle() } label: { Label("Style tips", systemImage: "questionmark.circle") }
                    .buttonStyle(.borderless).font(.caption)
                    .popover(isPresented: $showTips, arrowEdge: .bottom) { TipsView() }
            }
            if e.songChanged {
                Text("⚠️ Song changed. Go back to “\(e.track.title)” to keep syncing.").font(.caption).foregroundStyle(.orange)
            }
            switch e.phase {
            case .text: textPhase
            case .sync: syncPhase
            case .review: reviewPhase
            case .words: wordsPhase
            }
        }
        .padding(.horizontal, 16)
        .dropDestination(for: URL.self) { urls, _ in
            guard let u = urls.first, !e.songChanged else { return false }
            e.open(u); return true
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "lrc") ?? .plainText, .plainText]) {
            if case .success(let u) = $0 { e.open(u) }
        }
        .alert(inserting ? "Insert line below" : "Edit line",
               isPresented: Binding(get: { editIndex != nil }, set: { if !$0 { editIndex = nil } })) {
            TextField("Lyric", text: $draft)
            Button(inserting ? "Insert" : "Save") {
                if let i = editIndex { inserting ? e.insertLine(after: i, draft) : e.editLine(i, to: draft) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(inserting ? "The new line keeps its place, and you'll tap when it starts." : "Timing stays the same.")
        }
    }

    func wordNudge(_ d: Double) {
        let i = e.selected ?? e.playingLine
        if e.stamps.indices.contains(i) { e.nudgeWords(i, d) }
    }

    func arrowNudge(_ d: Double) {
        let i = e.selected ?? e.playingLine
        if e.stamps.indices.contains(i) { e.nudge(i, d) }
    }

    func hint(_ s: String) -> some View { Text(s).font(.caption).foregroundStyle(.secondary) }

    var textPhase: some View {
        VStack(alignment: .leading, spacing: 8) {
            hint("Step 1: paste the lyrics, one line each. Headers like [Chorus] are skipped. You can also add ♪ breaks live while syncing, or drop in an .lrc file.")
            TextEditor(text: $e.text)
                .font(.system(size: 14))
                .scrollContentBackground(.hidden)
                .padding(4).background(.quaternary.opacity(0.5)).clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("Cancel", action: close)
                Button("Insert ♪") { insertNote(into: &e.text) }.help("Instrumental break at the cursor")
                Button("Open .lrc…") { importing = true }.help("Load a synced .lrc file (or drag one in)").disabled(e.songChanged)
                Spacer()
                Text("\(syncableLines(e.text).count) lines").font(.caption).foregroundStyle(.secondary)
                Button("Start syncing ▶") { e.start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(syncableLines(e.text).isEmpty || e.songChanged)
            }
        }
    }

    func row(_ i: Int, stamp: Double?, highlight: Bool, nudge: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(spacing: 0) {
                if nudge {
                    Button { e.nudge(i, -0.5) } label: { Image(systemName: "chevron.left.2") }.help("0.5s earlier (⇧←)")
                    Button { e.nudge(i, -0.1) } label: { Image(systemName: "chevron.left") }.help("0.1s earlier (←)")
                }
                Text(stamp.map(lrcTime) ?? "[--:--.--]").padding(.horizontal, 2)
                if nudge {
                    Button { e.nudge(i, 0.1) } label: { Image(systemName: "chevron.right") }.help("0.1s later (→)")
                    Button { e.nudge(i, 0.5) } label: { Image(systemName: "chevron.right.2") }.help("0.5s later (⇧→)")
                }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .buttonStyle(HitStyle(size: 26))
            Text(e.lines[i])
                .font(.system(size: 16, weight: highlight ? .bold : .regular))
                .foregroundStyle(highlight ? Color.primary : Color.secondary)
            if e.wordsOverrun(i) {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    .help("These words run past the next line's start, so the end gets cut off. Select the line and press ⌥← to move its words earlier.")
            } else if e.lineWordsDone(i) {
                Image(systemName: "text.word.spacing").font(.caption).foregroundStyle(Color.accentColor)
                    .help("Word synced. ⌥←/⌥→ move just the words.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(nudge && i == e.selected ? 0.15 : 0)).padding(-2))
        .id(i)
    }

    var syncPhase: some View {
        VStack(alignment: .leading, spacing: 8) {
            hint(e.fixing != nil ? "Re-syncing one line. Press ↩ when it starts."
                 : e.done ? "All lines synced. Press ♪ (M) when the singing ends if the song finishes with music, then Review."
                 : "Step 2: press ↩ (or Tap) the moment each line starts. Press ♪ (M) when singing stops for a break. ⌫ undoes and rewinds. Right-click a line to fix its text.")
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(e.lines.indices, id: \.self) { i in
                            row(i, stamp: i < e.stamps.count && i != e.fixing ? e.stamps[i] : nil, highlight: i == e.idx)
                                .contextMenu { lineMenu(i) }
                        }
                    }
                    .padding(.vertical, 120)
                }
                .onAppear { proxy.scrollTo(e.idx, anchor: .center) }
                .onChange(of: e.idx) { _, i in withAnimation { proxy.scrollTo(i, anchor: .center) } }
            }
            HStack {
                Button("Back") { e.back() }
                Button("Undo ⌫") { e.undo() }
                    .keyboardShortcut(.delete, modifiers: [])
                    .disabled(e.stamps.isEmpty || e.fixing != nil)
                Button("Preview") { preview() }
                    .help("See the lines you've synced so far in the full lyrics view")
                    .disabled(e.stamps.isEmpty || e.fixing != nil)
                Spacer()
                Text("\(min(e.idx + 1, e.lines.count))/\(e.lines.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button("♪") { e.instrumental() }
                    .keyboardShortcut("m", modifiers: [])
                    .help("Singing stopped: mark an instrumental break now (M)")
                    .disabled(e.songChanged || e.fixing != nil)
                if e.done {
                    Button { e.phase = .review } label: { Text("Review ▶").frame(width: 80) }
                        .keyboardShortcut(.return, modifiers: [])
                        .buttonStyle(.borderedProminent)
                } else {
                    Button { e.tap() } label: { Text("Tap ↩").frame(width: 80) }
                        .keyboardShortcut(.return, modifiers: [])
                        .buttonStyle(.borderedProminent)
                        .disabled(e.songChanged)
                }
            }
        }
    }

    var wordsPhase: some View {
        VStack(alignment: .leading, spacing: 8) {
            hint(e.wordOnly ? "Re-syncing this line's words. Press ↩ the moment each highlighted word starts."
                 : "Word sync (optional): press ↩ (or Tap) the moment each highlighted word starts. Each line's first word already has its time." + (skipLineEnds ? "" : " On \"end\", press ↩ when a held last word stops, or just wait.") + " ⌫ steps back.")
            if let c = e.wcur {
                Spacer()
                VStack(alignment: .leading, spacing: 14) {
                    // The actual neighbors, ♪ breaks included, so a long instrumental before a line is visible.
                    if c.line > 0 {
                        Text(e.lines[c.line - 1] == note ? "♪ instrumental" : e.lines[c.line - 1])
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    Flow {
                        ForEach(e.words[c.line].indices, id: \.self) { j in
                            let w = e.words[c.line][j]
                            Text(w.text.trimmingCharacters(in: .whitespaces))
                                .font(.system(size: 24, weight: .bold))
                                .foregroundStyle(j < c.word ? Color.primary : j == c.word ? Color.white : Color.secondary.opacity(0.6))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor.opacity(j == c.word ? 1 : 0)))
                                .padding(.trailing, w.text.last?.isWhitespace == true ? 2 : -6)   // pieces of one word stay close
                        }
                        let atEnd = c.word == e.words[c.line].count
                        if !skipLineEnds { Label("end", systemImage: "stop.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(atEnd ? Color.white : Color.secondary.opacity(0.5))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(atEnd ? Color.accentColor : Color.secondary.opacity(0.12)))
                            .padding(.leading, 6).padding(.top, 6)
                            .help("Press ↩ when the last word stops, to time a held note. Or just wait: it moves on when the next line starts.") }
                    }
                    .animation(.easeOut(duration: 0.12), value: c)
                    if c.line + 1 < e.lines.count {
                        Text(e.lines[c.line + 1] == note ? "♪ instrumental" : e.lines[c.line + 1])
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Spacer()
            }
            HStack {
                Button("Done") { e.finishWords() }.help("Back to Review. Finished lines keep their word timing.")
                Button("Undo ⌫") { e.wordUndo() }.keyboardShortcut(.delete, modifiers: [])
                Button("Skip Line") { e.skipWordLine() }.help("Leave this line line-synced")
                Toggle("Line ends", isOn: Binding(get: { !skipLineEnds }, set: { skipLineEnds = !$0 }))
                    .toggleStyle(.checkbox)
                    .help("On: after each line's last word, ↩ on \"end\" times a held note. Off: go straight to the next line, for fast songs.")
                Spacer()
                if let c = e.wcur {
                    let all = e.lines.indices.filter(e.wordable)
                    Text("Line \((all.firstIndex(of: c.line) ?? 0) + 1)/\(all.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button { e.wordTap() } label: { Text("Tap ↩").frame(width: 80) }
                    .keyboardShortcut(.return, modifiers: [])
                    .buttonStyle(.borderedProminent)
                    .disabled(e.songChanged)
            }
        }
    }

    var reviewPhase: some View {
        VStack(alignment: .leading, spacing: 8) {
            hint("Step 3: play it back and watch. Click any line to re-sync just that one, right-click to fix its text or add a ♪ break. ←/→ nudge the last nudged (or playing) line, ⇧ for 0.5s, ⌥ to move just its words.")
            ScrollViewReader { proxy in
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let cur = e.playingLine
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(e.lines.indices, id: \.self) { i in
                            row(i, stamp: e.stamps[i], highlight: i == cur, nudge: true)
                                .contentShape(Rectangle())
                                .onTapGesture { e.fix(i) }
                                .contextMenu { lineMenu(i) }
                        }
                    }
                }
            }
            // Back from re-syncing a line or its words (or any edit): where you were, not the top.
            .onAppear { if let f = e.focusLine { DispatchQueue.main.async { proxy.scrollTo(f, anchor: .center) } } }   // after the lazy rows exist
            }
            HStack(spacing: 6) {
                Text("Shift all:").font(.caption).foregroundStyle(.secondary)
                Button("−0.1s") { e.shift(-0.1) }
                Button("+0.1s") { e.shift(0.1) }
                if e.anyWords {
                    Text("Words:").font(.caption).foregroundStyle(.secondary).padding(.leading, 6)
                    Button("−0.1s") { e.shiftAllWords(-0.1) }.help("Every line's words 0.1s earlier; lines stay put")
                    Button("+0.1s") { e.shiftAllWords(0.1) }.help("Every line's words 0.1s later; lines stay put")
                }
                Spacer()
                Button("♪ Here") { e.breakHere() }.help("Add an instrumental break where the song is playing now")
                Button(e.allWords ? "Redo Words" : e.anyWords ? "Continue Words ▶" : "Sync Words ▶") { e.startWords() }
                    .help("Optional: time each word, for word-by-word highlighting. Lines you skip stay line-synced.")
                    .disabled(!e.lines.indices.contains(where: e.wordable) || e.songChanged)
                Button("Preview") { preview() }.help("See your draft in the full lyrics view")
                Button("Copy LRC") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(e.lrc, forType: .string)
                }
            }
            .background {   // arrow-key nudges; off while typing in a field below
                Group {
                    Button("") { arrowNudge(-0.1) }.keyboardShortcut(.leftArrow, modifiers: [])
                    Button("") { arrowNudge(0.1) }.keyboardShortcut(.rightArrow, modifiers: [])
                    Button("") { arrowNudge(-0.5) }.keyboardShortcut(.leftArrow, modifiers: .shift)
                    Button("") { arrowNudge(0.5) }.keyboardShortcut(.rightArrow, modifiers: .shift)
                    Button("") { wordNudge(-0.1) }.keyboardShortcut(.leftArrow, modifiers: .option)
                    Button("") { wordNudge(0.1) }.keyboardShortcut(.rightArrow, modifiers: .option)
                    Button("") { wordNudge(-0.5) }.keyboardShortcut(.leftArrow, modifiers: [.option, .shift])
                    Button("") { wordNudge(0.5) }.keyboardShortcut(.rightArrow, modifiers: [.option, .shift])
                }
                .disabled(field != nil).opacity(0).frame(width: 0, height: 0)
            }

            Divider()
            TextField("Title", text: $e.title).focused($field, equals: "title")
            TextField("Artist", text: $e.artist).focused($field, equals: "artist")
            TextField("Album (required, use the single's name for singles)", text: $e.album).focused($field, equals: "album")
            hint("Duration \(fmt(e.track.duration)) from \(e.track.source)"
                 + (e.track.app.hasPrefix("com.apple.Music") || e.track.app == "com.spotify.client" ? ""
                    : ". ⚠️ YouTube length may not match the official release; sync from Music or Spotify if you can."))

            HStack {
                Button("Start over") { e.phase = .text }
                Spacer()
                if !e.status.isEmpty { Text(e.status).font(.caption).lineLimit(2) }
                if e.published {
                    Button("Done", action: close).buttonStyle(.borderedProminent)
                } else {
                    Button("Publish to LRCLIB") { e.publish() }
                        .buttonStyle(.borderedProminent)
                        .disabled(e.busy || [e.title, e.artist, e.album].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty })
                }
            }
        }
        .textFieldStyle(.roundedBorder)
    }
}

struct TipsView: View {
    let sections: [(String, [String])] = [
        ("Lyrics", [
            "One line per sung phrase, short enough to read at a glance.",
            "Write out every repeat. No “x2” or “[Chorus]” shortcuts.",
            "Capitalize the first word of each line.",
            "No commas or periods at the end of a line (? and ! are fine).",
            "Background vocals and ad-libs go in parentheses: I'm alright (alright)",
            "Write what's actually sung: “gonna”, “'cause”, slang and all. Don't censor unless it's the clean version.",
        ]),
        ("Syncing", [
            "Tap on the first syllable, not the breath before it.",
            "Press ♪ when singing stops for a solo or outro, so the last line doesn't stay lit.",
            "Most people tap 0.1–0.2s late. If every line feels behind in review, use Shift all −0.1s.",
        ]),
        ("Song info", [
            "Sync from Apple Music or Spotify, not YouTube, so the length matches the official release.",
            "Keep title, artist and album exactly as your player shows them; that's how the app finds lyrics.",
        ]),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(sections, id: \.0) { title, tips in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.headline)
                        ForEach(tips, id: \.self) { Text("• " + $0).fixedSize(horizontal: false, vertical: true) }
                    }
                }
                Text("Based on Musixmatch's style guide, the most widely followed convention for synced lyrics.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(16)
        }
        .frame(width: 340, height: 420)
    }
}

// MARK: - My synced songs

/// A song you published from the editor, to revisit or re-edit later. LRCLIB has no accounts, so this list is local.
struct SyncedSong: Codable, Identifiable, Equatable {
    var title, artist, album: String
    var duration: Double
    var app: String                  // player it was synced from

    var date = Date()
    var artURL: String?              // from Spotify/YouTube; nil → iTunes lookup
    var lrc: String?                 // exactly what was published, to notice if someone replaces it on LRCLIB
    var id: String { "\(artist)|\(title)".lowercased() }
}

/// Newest first; publishing a song again moves it to the top instead of adding a duplicate.
func addingSong(_ list: [SyncedSong], _ s: SyncedSong) -> [SyncedSong] { [s] + list.filter { $0.id != s.id } }

enum SyncedSongs {
    static let key = "syncedSongs"
    static func decode(_ d: Data) -> [SyncedSong] { (try? JSONDecoder().decode([SyncedSong].self, from: d)) ?? [] }
    static func save(_ l: [SyncedSong]) { UserDefaults.standard.set(try? JSONEncoder().encode(l), forKey: key) }
    static func add(_ s: SyncedSong) { save(addingSong(decode(UserDefaults.standard.data(forKey: key) ?? Data()), s)) }
}

/// What LRCLIB has now for exactly this title/artist/album/duration (what players using it get).
func lrclibNow(_ s: SyncedSong) async -> LR? {
    let q = ["track_name": s.title, "artist_name": s.artist, "album_name": s.album, "duration": String(Int(s.duration.rounded()))]
    guard let d = await lrclib("get", q) else { return nil }
    return try? JSONDecoder().decode(LR.self, from: d)
}

/// How many of our lines differ from theirs (text, or timing by more than 0.05s), plus lines added or removed.
func linesChanged(ours: String, theirs: String) -> Int {
    let a = parseLRC(ours), b = parseLRC(theirs)
    return zip(a, b).filter { $0.text != $1.text || abs($0.time - $1.time) > 0.05 }.count + abs(a.count - b.count)
}

/// The song's page on lrclib.net (looked up by exact title/artist/album/duration), else an LRCLIB search.
func openOnLRCLIB(_ s: SyncedSong) async {
    if let id = await lrclibNow(s)?.id {
        NSWorkspace.shared.open(URL(string: "https://lrclib.net/tracks/\(id)")!)
    } else if let k = "\(s.artist) \(s.title)".addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
        NSWorkspace.shared.open(URL(string: "https://lrclib.net/search/\(k)")!)
    }
}

struct SyncedSongsView: View {
    @AppStorage(SyncedSongs.key) private var raw = Data()

    var body: some View {
        let songs = SyncedSongs.decode(raw)
        Group {
            if songs.isEmpty {
                Text("Songs you publish from the sync editor show up here.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(songs) { s in
                    SyncedSongRow(s: s)
                    .contextMenu {
                        Button("Remove from List", role: .destructive) { SyncedSongs.save(songs.filter { $0.id != s.id }) }
                    }
                }
            }
        }
        .frame(minWidth: 360, minHeight: 240)
    }
}

struct SyncedSongRow: View {
    let s: SyncedSong
    @State private var art: NSImage?
    @State private var changed: Int?     // lines that differ from what you published; -1 = gone from LRCLIB
    static var arts: [String: NSImage] = [:]

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let art { Image(nsImage: art).resizable().aspectRatio(contentMode: .fill) }
                else { Image(systemName: "music.note").foregroundStyle(.secondary) }
            }
            .frame(width: 48, height: 48).background(.quaternary).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(s.title).font(.headline).lineLimit(1)
                Text([s.artist, s.album].filter { !$0.isEmpty }.joined(separator: " — ")).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 6) {
                    Text("Published \(s.date.formatted(.relative(presentation: .named)))").foregroundStyle(.tertiary)
                    switch changed {
                    case nil: EmptyView()
                    case 0: Label("Unchanged", systemImage: "checkmark.circle").foregroundStyle(.green)
                            .help("LRCLIB still has exactly what you published")
                    case -1: Label("Not on LRCLIB", systemImage: "questionmark.circle").foregroundStyle(.orange)
                            .help("LRCLIB has no synced lyrics for this title/artist/album/length any more")
                    case let n?: Label("Changed: \(n) line\(n == 1 ? "" : "s")", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            .help("Someone republished this song on LRCLIB since you did")
                    }
                }
                .font(.caption).labelStyle(.titleAndIcon)
            }
            Spacer()
            Button { Task { await openOnLRCLIB(s) } } label: { Image(systemName: "safari") }
                .help("Open on lrclib.net")
        }
        .buttonStyle(HitStyle(size: 30))
        .padding(.vertical, 2)
        .task(id: s.id) {
            art = Self.arts[s.id]
            if art == nil {
                let t = Track(title: s.title, artist: s.artist, album: s.album, duration: s.duration, source: "", app: s.app)
                var u = s.artURL
                if u == nil { u = await itunesArt(t) }
                if let u, let img = await fetchImage(u) { Self.arts[s.id] = img; art = img }
            }
            if let ours = s.lrc {
                let now = await lrclibNow(s)?.syncedLyrics
                changed = now.map { linesChanged(ours: ours, theirs: $0) } ?? -1
            }
        }
    }
}

struct SyncedSongsCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("My Synced Songs") { openWindow(id: "synced") }.keyboardShortcut("l", modifiers: [.command, .shift])
    }
}

// MARK: - Updates (GitHub Releases)

let repo = "hlqGit/lyrics-sync"

/// "v0.3.0" vs "0.2.0", compared numerically per component.
func isNewer(_ a: String, than b: String) -> Bool {
    func parts(_ s: String) -> [Int] { s.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0) ?? 0 } }
    let x = parts(a), y = parts(b)
    for i in 0..<max(x.count, y.count) {
        let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
        if p != q { return p > q }
    }
    return false
}

func runTool(_ exe: String, _ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try p.run(); p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw Msg(errorDescription: "\((exe as NSString).lastPathComponent) failed") }
}

@MainActor final class Updater: ObservableObject {
    static let shared = Updater()
    @Published var available: String?   // newer version, e.g. "0.3.0"
    @Published var status = ""
    @Published var notes = ""           // the release's patch notes (markdown)
    private var zipURL: URL?
    let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    func check(manual: Bool = false) async {
        struct Rel: Decodable {
            struct Asset: Decodable { let name: String; let browser_download_url: URL }
            let tag_name: String; let assets: [Asset]; let body: String?
        }
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        req.setValue("LyricsSync", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let r = try? JSONDecoder().decode(Rel.self, from: d) else {
            if manual { status = "Couldn't check for updates" }
            return
        }
        if isNewer(r.tag_name, than: current), let a = r.assets.first(where: { $0.name.hasSuffix(".zip") }) {
            available = r.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            zipURL = a.browser_download_url
            notes = r.body ?? ""
            status = ""
        } else if manual {
            status = "You're up to date (\(current))"
        }
    }

    /// Download, unzip, check it's really Lyrics, then quit; a tiny shell script swaps the bundle and relaunches.
    func install() async {
        guard let zipURL else { return }
        let target = Bundle.main.bundlePath
        guard FileManager.default.isWritableFile(atPath: (target as NSString).deletingLastPathComponent) else {
            status = "Can't write to \((target as NSString).deletingLastPathComponent)"; return
        }
        status = "Downloading…"
        do {
            let (zip, _) = try await URLSession.shared.download(from: zipURL)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lyrics-update-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try runTool("/usr/bin/ditto", ["-x", "-k", zip.path, dir.path])
            let newApp = dir.appendingPathComponent("Lyrics.app")
            guard Bundle(url: newApp)?.bundleIdentifier == Bundle.main.bundleIdentifier else {
                throw Msg(errorDescription: "download didn't contain Lyrics.app")
            }
            // Wait for this process to exit, move the old app aside, move the new one in (restore the old one if
            // that fails), then reopen.
            let script = """
            while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done
            rm -rf "$1.old"
            if mv "$1" "$1.old" && mv "$2" "$1"; then rm -rf "$1.old"; else [ -e "$1" ] || mv "$1.old" "$1"; fi
            open "$1"
            """
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", script, "sh", target, newApp.path]
            try p.run()
            NSApp.terminate(nil)
        } catch {
            status = "Update failed: \(error.localizedDescription)"
        }
    }
}

struct UpdateBanner: View {
    @ObservedObject var u = Updater.shared
    @State private var showNotes = false

    var body: some View {
        if u.available != nil || !u.status.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                Text(u.available.map { "Lyrics \($0) is available" } ?? u.status).font(.caption.bold())
                Spacer()
                if u.available != nil {
                    if !u.status.isEmpty { Text(u.status).font(.caption).lineLimit(1) }
                    if !u.notes.isEmpty {
                        Button("What's New") { showNotes.toggle() }.controlSize(.small)
                            .popover(isPresented: $showNotes, arrowEdge: .bottom) { PatchNotes(version: u.available ?? "", notes: u.notes) }
                    }
                    Button("Update & Restart") { Task { await u.install() } }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .disabled(u.status == "Downloading…")
                } else {
                    Button("OK") { u.status = "" }.controlSize(.small)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.15))
        }
    }
}

struct PatchNotes: View {
    let version: String, notes: String
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("What's new in \(version)").font(.headline)
                ForEach(Array(notes.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.enumerated()), id: \.offset) { _, l in
                    Text((try? AttributedString(markdown: l.replacingOccurrences(of: #"^\s*[-*]\s+"#, with: "• ", options: .regularExpression))) ?? AttributedString(l))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14).frame(width: 340, alignment: .leading)
        }
        .frame(maxHeight: 360)
    }
}

// MARK: - Entry + self-check

func selfTest() {
    let l = parseLRC("[ar:X]\n[00:01.50]Hello\n[00:10.00][01:02.25]Chorus\n[00:05.00]\n")
    precondition(l.map(\.time) == [1.5, 5, 10, 62.25], "times \(l.map(\.time))")
    precondition(l.map(\.text) == ["Hello", "", "Chorus", "Chorus"])
    precondition(lrcTag("al", in: "[ar:X]\n[al: Some EP ]\n[00:01.00]a") == "Some EP")
    precondition(lrcTag("al", in: "[00:01.00]a") == nil)
    let w = parseLRC("[00:10.00]<00:10.00>Hello <00:10.50>big <00:11.00>world<00:12.00>\n[00:20.00]Plain line")
    precondition(w[0].text == "Hello big world" && w[0].words.map(\.time) == [10, 10.5, 11], "words \(w[0].words)")
    precondition(w[1].text == "Plain line" && w[1].words.isEmpty)
    precondition(parseLRC("[00:05.00]Hey <00:05.80>there")[0].words.map(\.time) == [5, 5.8])
    // Boost matrix applied to an inverted color: gray stays put (it's the pivot), off-gray moves away from it.
    func boosted(_ c: Float, _ b: Double) -> Float { let m = contrastMatrix(b); return (m[0] + m[1] + m[2]) * c + m[4] }
    precondition(abs(boosted(0.5, 1) - 0.5) < 0.001 && boosted(0.45, 1) < 0.25 && boosted(0.45, 0) == 0.45)
    func auto(_ g: Float) -> Float { let m = autoMatrix(); return min(max((m[0] + m[1] + m[2]) * g + m[4], 0), 1) }
    precondition(auto(0.1) == 1 && auto(0.9) == 0, "auto: dark → white, light → black")
    let lf = parseLyricsfile("""
    version: '1.0'
    metadata:
      title: T
    lines:
    - text: As I reach
      start_ms: 4120
      end_ms: 8960
      words:
      - text: 'As '
        start_ms: 4120
      - text: 'I '
        start_ms: 4200
      - text: reach
        start_ms: 4240
    - text: ''
      start_ms: 9000
    - text: 'Breakin'' it'
      start_ms: 15350
    """)
    precondition(lf.count == 3 && lf[0].text == "As I reach" && lf[0].time == 4.12, "lyricsfile lines \(lf.map(\.text))")
    precondition(lf[0].words.map(\.text) == ["As ", "I ", "reach"] && lf[0].words.map(\.time) == [4.12, 4.2, 4.24])
    precondition(lf[1].text == "" && lf[1].words.isEmpty && lf[2].text == "Breakin' it" && lf[2].id == 2)
    let held = parseLyricsfile("lines:\n- text: a b\n  start_ms: 1000\n  end_ms: 5000\n  words:\n  - text: 'a '\n    start_ms: 1000\n  - text: b\n    start_ms: 1500\n")
    precondition(held[0].words.map(\.end) == [nil, 5], "line end_ms → last word's end \(held[0].words.map(\.end))")
    precondition(parseLRC("[00:01.00]<00:01.00>a <00:01.50>b<00:05.00>")[0].words.last?.end == 5)
    precondition(isHeld(text: "behind", seconds: 1.8) && !isHeld(text: "everything", seconds: 1.2)
                 && !isHeld(text: "everything ", seconds: 2) && isHeld(text: "oh", seconds: 1.5) && !isHeld(text: "oh", seconds: 1.2))
    precondition(wordPieces("Hello big  world") == ["Hello ", "big  ", "world"] && wordPieces("♪").count == 1)
    let yaml = lyricsfileYAML(title: "It's", artist: "A", album: "", duration: 200.5,
                           lines: [("Hello big world", 1.5, [(1.5, "Hello ", nil), (2.0, "big ", nil), (2.75, "world", 4.25)]), ("", 5, nil), ("Don't stop", 6, nil)],
                           plain: "Hello big world\n\nDon't stop")
    let back = parseLyricsfile(yaml)
    precondition(back.count == 3 && back[0].words.map(\.time) == [1.5, 2.0, 2.75] && back[0].words.map(\.text).joined() == "Hello big world",
                 "lyricsfile round trip \(back.map(\.text))")
    precondition(back[0].words.last?.end == 4.25 && yaml.contains("    end_ms: 4250\n    words:"))
    precondition(back[1].text == "" && back[2].text == "Don't stop" && back[2].time == 6 && back[2].words.isEmpty)
    precondition(yaml.contains("title: 'It''s'") && yaml.contains("duration_ms: 200500") && yaml.contains("plain: |\n  Hello big world\n\n  Don't stop"))
    precondition(clean("Song (Official Music Video)") == "Song")
    precondition(clean("Song (feat. Someone)") == "Song")
    precondition(clean("Song - Remastered 2011") == "Song")
    precondition(clean("Left Behind") == "Left Behind")
    let y = ytTrack(title: "Daft Punk - Get Lucky (Official Audio) ft. Pharrell", channel: "DaftPunkVEVO", album: "", duration: 0, app: "", source: "")
    precondition(y.artist == "Daft Punk" && y.title == "Get Lucky", "\(y)")
    let z = ytTrack(title: "Get Lucky", channel: "Daft Punk - Topic", album: "", duration: 0, app: "", source: "")
    precondition(z.artist == "Daft Punk" && z.title == "Get Lucky")
    precondition(lrcTime(62.25) == "[01:02.25]" && lrcTime(59.996) == "[01:00.00]" && lrcTime(-1) == "[00:00.00]")
    precondition(syncableLines("[Chorus]\n  Hello \n\nWorld\n[Verse 2]") == ["Hello", "World"])
    precondition(parseLRC(lrcTime(12.34) + " Hi").first.map { abs($0.time - 12.34) < 0.001 && $0.text == "Hi" } == true)
    // Easy target (first byte must be 0) to check the solver's comparison rule.
    let easy = "00" + String(repeating: "F", count: 62)
    let nonce = solveChallenge(prefix: "abc", target: easy)!
    precondition(Array(SHA256.hash(data: Data(("abc" + nonce).utf8))).first == 0)
    precondition(solveChallenge(prefix: "abc", target: "zz") == nil)
    let song = "Intro line\n\n[Chorus]\nLa la\n  La la \nEnd"
    precondition(nthLine(in: song, equalTo: "La la", occurrence: 0) == 3)
    precondition(nthLine(in: song, equalTo: "La la", occurrence: 1) == 4)   // second chorus line, not the first
    precondition(nthLine(in: song, equalTo: "La la", occurrence: 2) == nil)
    // Tint: a solid red image → red-ish hue, softened; solid grey → near white.
    func solid(_ c: NSColor) -> NSImage { NSImage(size: NSSize(width: 8, height: 8), flipped: false) { r in c.setFill(); r.fill(); return true } }
    let red = artTintHSB(solid(.red))!
    precondition((red.h < 0.03 || red.h > 0.97) && red.s > 0.4 && red.b > 0.9, "\(red)")
    precondition(artTintHSB(solid(.gray))!.s < 0.05)
    let two = parseLRC("[00:10.00]A\n[00:20.00]B")
    precondition(activeLine(two, position: 10.1, offset: 0) == 0 && activeLine(two, position: 10.1, offset: 0.25) == -1)   // + = later
    precondition(activeLine(two, position: 19.9, offset: -0.25) == 1 && activeLine(two, position: 5, offset: 0) == -1)
    // travel 100 at 50/s with 0.4s ramps: 2.4s slide, 5.4s cycle
    precondition(marqueeOffset(elapsed: 1, travel: 100, speed: 50, pause: 3) == 0)          // resting
    precondition(abs(marqueeOffset(elapsed: 4.2, travel: 100, speed: 50, pause: 3) + 50) < 0.001)   // halfway
    precondition(marqueeOffset(elapsed: 5.5, travel: 100, speed: 50, pause: 3) == 0)        // looped, resting again
    precondition(abs(marqueeOffset(elapsed: 3.2, travel: 100, speed: 50, pause: 3) + 2.5) < 0.001)  // easing in
    precondition(abs(marqueeOffset(elapsed: 5.3, travel: 100, speed: 50, pause: 3) + 99.375) < 0.001) // easing out
    let a = marqueeOffset(elapsed: 4.0, travel: 100, speed: 50, pause: 3), b = marqueeOffset(elapsed: 4.1, travel: 100, speed: 50, pause: 3)
    precondition(abs((a - b) - 5) < 0.001)                                                   // cruising: exactly 50/s, no peak
    precondition(clampScale(1.0 + 0.1) == 1.1 && clampScale(0.6) == 0.7 && clampScale(1.65) == 1.6 && clampScale(0.7 + 0.1 + 0.1) == 0.9)
    let old = Draft(phase: .sync, text: "a", lines: ["a"], stamps: [1.5], title: "T", artist: "A", album: "", saved: Date(timeIntervalSinceNow: -31 * 86400))
    var new = old; new.saved = Date(); new.phase = .review
    precondition(freshDrafts(["old": old, "new": new]).keys.sorted() == ["new"])
    precondition(try! JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(new)) == new)   // survives a save
    let s1 = SyncedSong(title: "Song", artist: "Band", album: "LP", duration: 200, app: "")
    var s1b = s1; s1b.album = "Single"
    let s2 = SyncedSong(title: "Other", artist: "Band", album: "LP", duration: 100, app: "")
    precondition(addingSong(addingSong(addingSong([], s1), s2), s1b).map(\.album) == ["Single", "LP"])   // republish moves up, no dupe
    let mine = "[00:01.00] A\n[00:02.00] B\n[00:03.00] C"
    precondition(linesChanged(ours: mine, theirs: mine) == 0)
    precondition(linesChanged(ours: mine, theirs: "[00:01.02] A\n[00:02.50] B\n[00:03.00] C!") == 2)   // 0.02s is noise
    precondition(linesChanged(ours: mine, theirs: "[00:01.00] A\n[00:02.00] B") == 1)                   // a line removed
    precondition(artCandidates("https://i.ytimg.com/vi/qF232RR-NvM/hqdefault.jpg?sqp=x&rs=y")
                 == ["https://i.ytimg.com/vi/qF232RR-NvM/maxresdefault.jpg", "https://i.ytimg.com/vi/qF232RR-NvM/hqdefault.jpg?sqp=x&rs=y"])
    precondition(artCandidates("https://i.scdn.co/image/abc") == ["https://i.scdn.co/image/abc"])
    let hits = [(track: "Neurotoxin", artist: "Evil Neuro")]
    precondition(shouldSwap(hits, title: "Evil", artist: "Neurotoxin"))                 // YouTube "Neurotoxin - Evil"
    precondition(!shouldSwap(hits, title: "Neurotoxin", artist: "Evil Neuro"))          // already right
    precondition(!shouldSwap([], title: "Evil", artist: "Neurotoxin"))                  // offline / no results: leave it
    precondition(!shouldSwap(hits + [(track: "Evil", artist: "Neurotoxin")], title: "Evil", artist: "Neurotoxin"))   // both exist: trust the title
    precondition(ytTrack(title: "A - B", channel: "", album: "", duration: 0, app: "", source: "").swappable)
    precondition(isNewer("v0.3.0", than: "0.2.0") && isNewer("0.10.0", than: "0.9.1") && isNewer("1.0", than: "0.9.9"))
    precondition(!isNewer("v0.2.0", than: "0.2.0") && !isNewer("0.2", than: "0.2.0") && !isNewer("0.1.9", than: "0.2.0"))
    print("all tests passed")
}

@main enum Entry {
    static func main() {
        if CommandLine.arguments.contains("--test") { selfTest(); return }
        LyricsApp.main()
    }
}
