import Cocoa
import ApplicationServices
import CoreAudio
import AudioToolbox
import AVFoundation
import QuartzCore
import Metal
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import IOSurface
import ObjectiveC
import ServiceManagement

// Docktave - the replica Dock dances to the system audio.
//   Left-click the menu-bar icon : turn music mode on/off.
//   Right-click / Ctrl-click     : menu (Dock report, quit).
//   While dancing, the replica is a working Dock: click an icon to open it, right-click for its menu.
// The version comes from the installer (Info.plist): one place to bump it.

let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
// The app itself runs in English, so ask the *system* language for the Dock's direction.
let systemIsRTL: Bool = Locale.Language(identifier: Locale.preferredLanguages.first ?? "en").characterDirection == .rightToLeft
let noAudioObject = AudioObjectID(kAudioObjectUnknown)

// MARK: - Tuning values

enum Metrics {                                   // look of the replica (compare with the real Dock)
    static let iconTopInset: CGFloat = 14        // top of Dock cell -> top of the icon image
    static let dotFromBottom: CGFloat = 0.6      // "app is running" dot, from the bottom of the cell
    static let glassRadius: CGFloat = 26
    static let glassVariant = 2                  // NSGlassEffectView's private "dock" material
    static let backdropRefreshSeconds: Double = 1.2
    static let glassDropY: CGFloat = 4.7         // the real glass sits this much lower than the Dock cells
    static let badgeDiameter: CGFloat = 25
    static let badgeCenterDX: CGFloat = 21       // badge centre, horizontal distance from the cell centre
    static let badgeCenterFromTop: CGFloat = 27  // badge centre, distance below the top of the cell
    static let badgeFontSize: CGFloat = 14
    static let labelGap: CGFloat = 16            // icon top -> the point of the name label
    static let slideInSeconds: Double = 0.32     // only when the real Dock is hidden (auto-hide)
    static let slideOutSeconds: Double = 0.24
    static let fadeInSeconds: Double = 0.10      // handoff: the replica appears exactly over the real Dock
    static let handoffSeconds: Double = 0.28     // ... the real Dock hides underneath, then the dance starts
    static let returnSeconds: Double = 0.45      // on exit, the real Dock comes back underneath ...
    static let fadeOutSeconds: Double = 0.20     // ... and the replica fades away on top of it
    static let handoverSeconds: Double = 0.5     // cover mode: the replica dissolves into the real Dock
    static let wipeFeather: CGFloat = 16          // the soft edge where the real Dock shows through on exit
    static let layoutSeconds: Double = 0.09      // icons glide to their new place when the Dock changes
    static let pollSeconds: Double = 0.5         // how often the real Dock is re-read while dancing
}

/// The replica's measurements, taken from the real Dock itself (see Calibrator). Until the first
/// measurement the defaults from Metrics are used. Kept between launches.
enum Geometry {
    private static let key = "dockGeometry.v1"
    static var measured = false
    static var iconSize: CGFloat?                     // nil = the Dock's tile size setting
    static var iconTop: CGFloat = Metrics.iconTopInset    // icon top, below the top of its Dock cell
    static var iconDX: CGFloat = 0                    // icon centre, right of its cell's centre
    static var glassLeft: CGFloat = 0                 // glass left edge minus the Dock list's left edge
    static var glassRight: CGFloat = 0                // glass right edge minus the Dock list's right edge
    static var glassBelow: CGFloat = Metrics.glassDropY   // glass bottom, below the bottom of the Dock cells
    static var glassHeight: CGFloat?                  // nil = the cell height
    static var glassRadius: CGFloat = Metrics.glassRadius
    /// Where the real Dock draws a notification badge, relative to its icon (found in the Dock's picture):
    /// its centre from the icon's leading edge and from its top, and its height, all as parts of the icon size.
    static var badge: (x: CGFloat, y: CGFloat, d: CGFloat)?

    /// The measurements as taken, and the Dock cell height they were taken at ("cell").
    private static var raw: [String: Double] = [:]
    private static var fittedCell: CGFloat = 0

    static func load() {
        raw = (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]
        fittedCell = 0
        apply(scale: 1)
        measured = !raw.isEmpty && raw["cell"] != nil
    }

    /// The Dock's size can change (System Settings, or more apps making it shrink to fit): every
    /// measurement belongs to one cell height. For another one they are scaled to it as a good first
    /// guess, and `measured` is false, so the next start measures again before showing.
    static func fit(cell: CGFloat) {
        guard cell > 1, abs(cell - fittedCell) > 0.25 else { return }
        fittedCell = cell
        guard let at = raw["cell"], at > 1 else { apply(scale: 1); measured = false; return }
        let r = cell / CGFloat(at)
        apply(scale: r)
        measured = abs(r - 1) < 0.01
    }

    private static func apply(scale r: CGFloat) {
        func v(_ k: String) -> CGFloat? { raw[k].map { CGFloat($0) * r } }
        iconSize = v("iconSize")
        iconTop = v("iconTop") ?? Metrics.iconTopInset * r
        iconDX = v("iconDX") ?? 0
        glassLeft = v("glassLeft") ?? 0
        glassRight = v("glassRight") ?? 0
        glassBelow = v("glassBelow") ?? Metrics.glassDropY * r
        glassHeight = v("glassHeight")
        glassRadius = v("glassRadius") ?? Metrics.glassRadius * r
    }

    /// Keep new measurements (merged over the previous ones). They are used from the next load().
    /// What the icons in the real Dock's picture showed: shift the icons by (dx, dy) points (y down) and size
    /// them by `size` (a part of the current size). Small, steady differences only.
    static func correct(dx: CGFloat, dy: CGFloat, size: CGFloat, current s: CGFloat, cell: CGFloat) {
        guard abs(dx) >= 0.25 || abs(dy) >= 0.25 || abs(size - 1) >= 0.01 else { return }
        if abs(size - 1) < 0.08 {
            // the size grows around the centre: keep the centre where it was found
            let ns = s * size
            iconTop += dy - (ns - s) / 2
            iconSize = ns
        } else {
            iconTop += dy
        }
        iconDX += dx
        var v = current()
        v["cell"] = Double(cell)
        store(v)
        raw = v
        fittedCell = cell
        measured = true
        NSLog("Docktave: placement corrected by (\(dx), \(dy)), size x\(size)")
    }

    /// The values in use now (for this Dock size), as stored keys.
    static func current() -> [String: Double] {
        var d: [String: Double] = ["iconTop": Double(iconTop), "iconDX": Double(iconDX), "glassLeft": Double(glassLeft),
                                   "glassRight": Double(glassRight), "glassBelow": Double(glassBelow),
                                   "glassRadius": Double(glassRadius)]
        if let s = iconSize { d["iconSize"] = Double(s) }
        if let h = glassHeight { d["glassHeight"] = Double(h) }
        return d
    }

    static func store(_ values: [String: Double]) {
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]
        // measurements at another Dock size are of no use next to these: start over
        if let c = values["cell"], let old = d["cell"], abs(c - old) > 0.25 { d = [:] }
        for (k, v) in values { d[k] = v }
        UserDefaults.standard.set(d, forKey: key)
    }

    static func describe() -> String {
        let f = { (x: CGFloat?) in x.map { String(format: "%.2f", Double($0)) } ?? "default" }
        return "measured=\(measured) iconSize=\(f(iconSize)) iconTop=\(f(iconTop)) iconDX=\(f(iconDX)) " +
               "glassLeft=\(f(glassLeft)) glassRight=\(f(glassRight)) glassBelow=\(f(glassBelow)) " +
               "glassHeight=\(f(glassHeight)) glassRadius=\(f(glassRadius))"
    }
}

enum Physics {                                   // feel of the dance: Taeem 5.138, made tighter (points, seconds)
    // 0.9 used Taeem's 3400 pt/s². Higher gravity with proportionally faster impulses keeps the same
    // heights but shortens every flight: an 88 pt jump peaks after ~175 ms instead of ~230 ms.
    // (1.0 tried 8000: tighter, but beats in the air added too little and it felt less sensitive.)
    static let gravity: CGFloat = 6000
    static let restitution: CGFloat = 0.38       // elastic landing
    static let restSpeed: CGFloat = 130          // slower than this on landing = stop bouncing
    static let step: Double = 1.0 / 240.0        // fixed physics step
    // Impulse per band (kick, bass, snare, hat): Taeem's values x sqrt(6000 / 3400) x 1.1 (a little livelier).
    static let impulse: [CGFloat] = [706, 470, 394, 176]   // 1.2 x 1.15: more visible pushes in the air
    static let voiceWeight: [CGFloat] = [0.91, 0.69, 0.69, 0.69]
    static let maxPeak: CGFloat = 360            // highest launch from the Dock
    static let dynamicsMin: CGFloat = 0.8        // a breakdown, against the song's last seconds: 80%
    static let dynamicsMax: CGFloat = 1.3        // a drop or a chorus: up to 130%
    static let maxLimitHeight: CGFloat = 550     // speed cap while airborne, as a height
    static let topMargin: CGFloat = 20           // icons never reach closer than this to the screen top
    static let pullStrength: CGFloat = 0.82      // gaps in the music make gravity up to 1.82x
    static let warmupSeconds: Double = 0.35      // gradual start, no sudden jump
    static let landingGravityMul: CGFloat = 2.2  // when turning the mode off
    static let landingRestitution: CGFloat = 0.2
    // Individuality: every icon hears the whole mix, but leans toward some instruments (bass in the middle
    // of the Dock, hats toward the ends, each with its own +-20% taste) and has its own weight (+-10%
    // gravity, so flights drift out of step) and its own pause on the Dock between jumps.
    static let tasteJitter: CGFloat = 0.20
    static let weightJitter: CGFloat = 0.10
    // Squash and stretch (visual only): a spring on the icon's proportions.
    static let squashStiffness: CGFloat = 1400
    static let squashDamping: CGFloat = 0.32
    static let impactSquash: CGFloat = 0.00009   // squash amount per point/s of landing speed
    static let maxStretch: CGFloat = 0.09        // taller and narrower while flying fast
    static let clickHop: CGFloat = 46            // an icon you click hops this high
    // The start: the liquid's rising wave ejects every icon from rest, into the dance.
    static let ejectDelay: Double = 0.40         // after the replica appears: when the wave reaches the icons
    static let ejectHeight: CGFloat = 80         // typical height of that first launch (70%...130%)
    // Static shadow left on the Dock where a flying icon rests.
    static let shadowAlpha: CGFloat = 0.42
    static let keyPeak: CGFloat = 460            // a note played on the Dock: a strong, clear hop
}

enum Gesture {
    static let threshold: CGFloat = 36           // points of two-finger travel to switch
}

@inline(__always) func clamp01(_ x: CGFloat) -> CGFloat { min(1, max(0, x)) }
@inline(__always) func clamp01(_ x: Double) -> Double { min(1, max(0, x)) }
@inline(__always) func smooth(_ x: CGFloat) -> CGFloat { let t = clamp01(x); return t * t * (3 - 2 * t) }


/// Timings of each start, in ~/Library/Logs/Docktave.log (to find what makes a start slow).
enum Trace {
    private static var mark: Double = 0
    private static let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Docktave.log")
    static func begin(_ what: String) { mark = CACurrentMediaTime(); note("— " + what) }
    static func step(_ what: String) { note(String(format: "%6.0f ms  %@", (CACurrentMediaTime() - mark) * 1000, what)) }
    static func note(_ line: String) {
        let text = "\(Date()) \(line)\n"
        guard let data = text.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}
// MARK: - Accessibility helpers

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(el, name as CFString, &value)
    return err == .success ? (value as AnyObject?) : nil
}

func axPoint(_ el: AXUIElement) -> CGPoint? {
    guard let v = axAttr(el, "AXPosition"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    AXValueGetValue(v as! AXValue, .cgPoint, &p)
    return p
}

func axSize(_ el: AXUIElement) -> CGSize? {
    guard let v = axAttr(el, "AXSize"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    AXValueGetValue(v as! AXValue, .cgSize, &s)
    return s
}

func f1(_ x: CGFloat) -> String { String(format: "%.1f", Double(x)) }
func rectStr(_ r: CGRect) -> String { "x=\(f1(r.minX)) y=\(f1(r.minY)) w=\(f1(r.width)) h=\(f1(r.height))" }

func ensureAccessibility() -> Bool {
    let opts = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
    if AXIsProcessTrustedWithOptions(opts) { return true }
    let alert = NSAlert()
    alert.messageText = "Accessibility permission needed"
    alert.informativeText = "Switch Docktave on in System Settings > Privacy & Security > Accessibility, then try again."
    alert.addButton(withTitle: "Open Settings")
    alert.addButton(withTitle: "Cancel")
    NSApp.activate(ignoringOtherApps: true)
    if alert.runModal() == .alertFirstButtonReturn,
       let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
        NSWorkspace.shared.open(url)
    }
    return false
}

func showAudioError(_ text: String) {
    let a = NSAlert()
    a.messageText = "Docktave can't hear the system audio"
    a.informativeText = text + "\n\nCheck System Settings > Privacy & Security > Screen & System Audio Recording, and allow Docktave under \"System Audio Recording Only\"."
    a.addButton(withTitle: "Open Settings")
    a.addButton(withTitle: "OK")
    NSApp.activate(ignoringOtherApps: true)
    if a.runModal() == .alertFirstButtonReturn,
       let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Dock reading

struct DockItem {
    let index: Int
    let title: String
    let subrole: String
    let running: String
    let badge: String?
    let rect: CGRect?      // screen coordinates, origin top-left
    let path: String?
    let extra: String?
    let element: AXUIElement
}

enum DockProbe {
    static let iconDir = NSTemporaryDirectory() + "docktave-icons"

    static func readItems() -> (list: CGRect?, items: [DockItem])? {
        guard let dockApp = NSRunningApplication
                .runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let dock = AXUIElementCreateApplication(dockApp.processIdentifier)
        guard let top = axAttr(dock, "AXChildren") as? [AXUIElement], let list = top.first else { return nil }

        var listRect: CGRect? = nil
        if let p = axPoint(list), let s = axSize(list) { listRect = CGRect(origin: p, size: s) }

        let els = (axAttr(list, "AXChildren") as? [AXUIElement]) ?? []
        var items: [DockItem] = []
        for (i, el) in els.enumerated() {
            let title = (axAttr(el, "AXTitle") as? String) ?? "-"
            let subrole = (axAttr(el, "AXSubrole") as? String) ?? "-"
            let running = (axAttr(el, "AXIsApplicationRunning") as? Bool).map { "\($0)" } ?? "-"
            let badge = axAttr(el, "AXStatusLabel") as? String
            var extra: String? = nil
            if subrole == "AXTrashDockItem" {
                var names: CFArray?
                if AXUIElementCopyAttributeNames(el, &names) == .success, let n = names as? [String] {
                    let all = n.map { name in "\(name)=\(axAttr(el, name).map { "\($0)" } ?? "nil")" }.joined(separator: "; ")
                    extra = String(all.prefix(700))
                }
            }
            var rect: CGRect? = nil
            if let p = axPoint(el), let s = axSize(el) { rect = CGRect(origin: p, size: s) }
            var path: String? = nil
            if let u = axAttr(el, "AXURL") as? URL, u.isFileURL { path = u.path }
            items.append(DockItem(index: i, title: title, subrole: subrole, running: running,
                                  badge: badge, rect: rect, path: path, extra: extra, element: el))
        }
        return (listRect, items)
    }

    static func trashIsFull() -> Bool {
        let path = NSHomeDirectory() + "/.Trash"
        if let names = try? FileManager.default.contentsOfDirectory(atPath: path) {
            return names.contains { $0 != ".DS_Store" }
        }
        // Listing the Trash needs Full Disk Access; the entry count in the folder's link count does not.
        var st = stat()
        if stat(path, &st) == 0 { return st.st_nlink > 2 }
        return false
    }

    /// The Dock's own trash icon is not exposed anywhere, so we try the system's named trash images first.
    static func trashIcon() -> NSImage? {
        let full = trashIsFull()
        let core = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/"
        if let img = NSImage(named: full ? NSImage.trashFullName : NSImage.trashEmptyName) { return img }
        if let img = NSImage(contentsOfFile: core + (full ? "FullTrashIcon.icns" : "TrashIcon.icns")) { return img }
        return NSWorkspace.shared.icon(forFile: NSHomeDirectory() + "/.Trash")
    }

    static func saveIcon(_ icon: NSImage, name: String) -> Bool {
        let copy = (icon.copy() as? NSImage) ?? icon
        copy.size = NSSize(width: 128, height: 128)
        guard let tiff = copy.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return false }
        let safe = name.replacingOccurrences(of: "/", with: "_")
        do { try png.write(to: URL(fileURLWithPath: "\(iconDir)/\(safe).png")); return true } catch { return false }
    }

    static func makeReport(audio: String) -> String {
        var out: [String] = []
        out.append("Docktave \(appVersion) - Dock report")
        out.append("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        out.append("")

        let prefs = UserDefaults(suiteName: "com.apple.dock")
        out.append("== Dock settings ==")
        out.append("autohide:      \(prefs?.bool(forKey: "autohide") ?? false)")
        out.append("orientation:   \(prefs?.string(forKey: "orientation") ?? "bottom (default)")")
        out.append("tilesize:      \(prefs?.object(forKey: "tilesize").map { "\($0)" } ?? "default")")
        out.append("magnification: \(prefs?.bool(forKey: "magnification") ?? false)")
        out.append("system RTL:    \(systemIsRTL)")
        out.append("output is Bluetooth: \(SystemAudioTap.outputIsBluetooth())")
        out.append("trash full (detected): \(trashIsFull())")
        out.append("audio: \(audio)")
        out.append("geometry: \(Geometry.describe())")
        out.append("")

        out.append("== Screens (Cocoa coords, origin bottom-left) ==")
        for (i, s) in NSScreen.screens.enumerated() {
            out.append("screen \(i): frame[\(rectStr(s.frame))] visible[\(rectStr(s.visibleFrame))] scale=\(s.backingScaleFactor)")
        }
        out.append("")

        guard let data = readItems() else {
            out.append("ERROR: could not read the Dock (is Accessibility enabled for Docktave?)")
            return out.joined(separator: "\n")
        }
        if let l = data.list {
            out.append("== Dock list frame (screen coords, origin top-left) ==")
            out.append(rectStr(l))
            out.append("")
        }

        try? FileManager.default.createDirectory(atPath: iconDir, withIntermediateDirectories: true)
        out.append("== \(data.items.count) items ==")
        for it in data.items {
            out.append("[\(it.index)] \(it.title) | \(it.subrole) | running=\(it.running) | badge=\(it.badge ?? "-")")
            out.append("     \(it.rect.map(rectStr) ?? "no geometry")")
            var note = "-"
            if let p = it.path {
                note = p
                if saveIcon(NSWorkspace.shared.icon(forFile: p), name: "\(it.index)_\(it.title)") { note += "  [icon saved]" }
            }
            out.append("     \(note)")
            if let x = it.extra { out.append("     attrs: \(x)") }
        }

        // Trash candidates: tell Claude which one matches your Dock.
        out.append("")
        out.append("== Trash icon candidates (saved as trash_*.png) ==")
        let core = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/"
        let cands: [(String, NSImage?)] = [
            ("trash_A_named_empty", NSImage(named: NSImage.trashEmptyName)),
            ("trash_B_named_full", NSImage(named: NSImage.trashFullName)),
            ("trash_C_forFile", NSWorkspace.shared.icon(forFile: NSHomeDirectory() + "/.Trash")),
            ("trash_D_coretypes_empty", NSImage(contentsOfFile: core + "TrashIcon.icns")),
            ("trash_E_coretypes_full", NSImage(contentsOfFile: core + "FullTrashIcon.icns"))
        ]
        for (name, img) in cands {
            if let img = img, saveIcon(img, name: name) { out.append("\(name): saved") } else { out.append("\(name): not available") }
        }
        out.append("The replica uses: A (empty) / B (full) first.")
        out.append("")
        out.append("Icons saved in: \(iconDir)")
        return out.joined(separator: "\n")
    }
}


// MARK: - Beat analysis (a direct port of Taeem 5.138's MusicSpectrum)

enum BeatKind: Int { case kick = 0, bass, snare, hat }

struct BeatEvent {
    let t: Double          // CACurrentMediaTime() when detected
    let kind: BeatKind
    let strength: Float    // 0 ... 1
}

struct AudioFrame {
    static let specCount = 24
    var env: [CGFloat] = [0, 0, 0, 0]   // kick, bass, snare, hat envelopes (0...1)
    var magnet: CGFloat = 1             // 1 = the music paused, pull the icons home
    var level: CGFloat = 0              // Taeem's "pressure": overall loudness
    var spec: [CGFloat] = [CGFloat](repeating: 0, count: AudioFrame.specCount)   // low -> high, for the cloud
    // Low-latency envelopes straight from the samples (no FFT window delay): a kick low-pass and
    // eight band-passes from 55 Hz to 8 kHz. Linear amplitude, after the automatic gain.
    var kickEnv: CGFloat = 0
    var bandEnv: [CGFloat] = [CGFloat](repeating: 0, count: FilterBank.count)
    var pump: CGFloat = 0               // set by the controller: the gated kick, 0...1
    var chroma: [Double] = [Double](repeating: 0, count: 12)   // pitch classes C…B over the last seconds
    var loudness: Double = 0            // the music's own RMS (before the automatic gain), 0…1
}

/// RBJ biquads, transposed direct form II.
struct Biquad {
    var b0 = 0.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var z1 = 0.0, z2 = 0.0

    @inline(__always) mutating func run(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    static func bandpass(_ f: Double, q: Double, rate: Double) -> Biquad {
        let w = 2 * Double.pi * f / rate, alpha = sin(w) / (2 * q), a0 = 1 + alpha
        return Biquad(b0: alpha / a0, b1: 0, b2: -alpha / a0, a1: -2 * cos(w) / a0, a2: (1 - alpha) / a0)
    }

    static func lowpass(_ f: Double, q: Double, rate: Double) -> Biquad {
        let w = 2 * Double.pi * f / rate, alpha = sin(w) / (2 * q), a0 = 1 + alpha, c = cos(w)
        return Biquad(b0: (1 - c) / 2 / a0, b1: (1 - c) / a0, b2: (1 - c) / 2 / a0, a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }
}

/// Kick low-pass + 8 band-passes, each with its own envelope follower. Bass is held longer,
/// highs are snappier (per-band attack and release, as good visualizers do).
struct FilterBank {
    static let count = 9
    static let centers: [Double] = [55, 110, 220, 440, 880, 1760, 3520, 8000, 13000]
    private var filters: [Biquad] = []      // [0] = kick (two low-pass stages), [1] second stage, [2...] bands
    private var attack: [Double] = []
    private var release: [Double] = []
    private(set) var env = [Double](repeating: 0, count: FilterBank.count + 1)   // [0] kick, [1...8] bands

    init(rate: Double) {
        func coef(_ seconds: Double) -> Double { 1 - exp(-1 / (seconds * rate)) }
        let nyquistSafe = rate * 0.45
        filters = [Biquad.lowpass(120, q: 0.707, rate: rate), Biquad.lowpass(120, q: 0.707, rate: rate)]
        attack = [coef(0.003)]
        release = [coef(0.120)]
        for (i, f) in FilterBank.centers.enumerated() {
            filters.append(Biquad.bandpass(min(f, nyquistSafe), q: 1.1, rate: rate))
            let t = Double(i) / Double(FilterBank.count - 1)          // 0 = lowest band, 1 = highest
            attack.append(coef(0.006 - 0.0045 * t))
            release.append(coef(0.150 - 0.085 * t))
        }
    }

    @inline(__always) mutating func push(_ x: Double) {
        let k1 = filters[0].run(x)
        let k = filters[1].run(k1)
        let a0 = abs(k)
        env[0] += (a0 - env[0]) * (a0 > env[0] ? attack[0] : release[0])
        for b in 0..<FilterBank.count {
            let y = filters[b + 2].run(x)
            let a = abs(y)
            let i = b + 1
            env[i] += (a - env[i]) * (a > env[i] ? attack[i] : release[i])
        }
    }
}

final class EventQueue {
    private let lock = NSLock()
    private var items: [BeatEvent] = []
    func push(_ e: BeatEvent) { lock.lock(); items.append(e); lock.unlock() }
    func drain() -> [BeatEvent] {
        lock.lock()
        let r = items
        items.removeAll(keepingCapacity: true)
        lock.unlock()
        return r
    }
}

/// Near-zero-latency transient detector over the whole spectrum. Each of the ten sample-rate envelopes
/// (kick low-pass + 55 Hz ... 13 kHz) has its own detector: a sharp rise over the last ~10 ms above that band's
/// own adaptive threshold. Bands are grouped like Taeem's voices: bass up to ~300 Hz, mids (vocals, chords,
/// leads, toms, claps) 440 Hz-1.8 kHz, highs (snare snap, hats, cymbals) above. A voice fires when any of its
/// bands does. Attribution: a hit counts for mids/highs only if that range really gained energy compared
/// with the others (a kick's click or a synth's attack also lights up neighbouring bands).
struct FastOnsets {
    static let hop = 64                                   // ~1.3 ms
    private static let lookback = 8                       // updates: ~10 ms
    private static let voiceOf = [0, 1, 1, 1, 2, 2, 2, 3, 3, 3]
    private let minRise: [Double] = [0.50, 0.45, 0.45, 0.45, 0.50, 0.50, 0.50, 0.50, 0.55, 0.55]  // ln units / 10 ms
    private let floor: [Double] = [0.010, 0.008, 0.008, 0.006, 0.004, 0.004, 0.003, 0.003, 0.002, 0.002]
    private var logHist = [[Double]](repeating: [Double](repeating: -12, count: 8), count: 10)
    private var linHist = [[Double]](repeating: [Double](repeating: 0, count: 8), count: 10)
    private var pos = 0
    private var mean = [Double](repeating: 0.05, count: 10)
    private var dev = [Double](repeating: 0.05, count: 10)
    private var peak = [Double](repeating: 0.01, count: 10)
    private var armed = [Bool](repeating: true, count: 10)
    private var last = [Int64](repeating: -1_000_000, count: 4)
    private let gapSamples: [Int64]
    private let peakDecay: Double
    private let holdSamples: Int64
    private var held: [(voice: Int, at: Int64, strength: Double)] = []
    private var lastKickAt: Int64 = -1_000_000

    init(rate: Double) {
        holdSamples = Int64(0.015 * rate)
        gapSamples = [0.105, 0.090, 0.075, 0.055].map { Int64($0 * rate) }
        peakDecay = exp(-Double(FastOnsets.hop) / (rate * 3))       // ~3 s memory of each band's loudest
    }

    mutating func update(_ env: [Double], sampleCount: Int64, emit: (BeatKind, Double) -> Void) {
        var best: [Double] = [0, 0, 0, 0]
        var gained: [Double] = [0, 0, 0, 0]
        let bands = min(env.count, 10)
        for b in 0..<bands {
            let e = env[b]
            let v = FastOnsets.voiceOf[b]
            let l = log(e + 1e-5)
            let rise = l - logHist[b][pos]
            logHist[b][pos] = l
            gained[v] += max(0, e - linHist[b][pos])
            linHist[b][pos] = e
            peak[b] = max(e, peak[b] * peakDecay)
            let r = max(0, rise)
            mean[b] += (r - mean[b]) * 0.004
            dev[b] += (abs(r - mean[b]) - dev[b]) * 0.004
            let threshold = max(minRise[b], mean[b] + 2.5 * dev[b])
            if armed[b] && rise > threshold && e > floor[b] && e > 0.08 * peak[b] {
                let strength = clamp01(0.2 + 0.45 * log(rise / threshold) + 0.35 * sqrt(e / max(peak[b], 1e-6)))
                best[v] = max(best[v], strength)
                armed[b] = false
            }
            if rise < threshold * 0.4 { armed[b] = true }
        }
        pos = (pos + 1) % FastOnsets.lookback

        // Attribution by energy actually gained.
        if best[3] > 0 && gained[3] < 0.5 * gained[2] { best[3] = 0 }      // mostly a mid-range attack
        if best[2] > 0 && gained[2] < 0.5 * gained[0] { best[2] = 0 }      // mostly the kick

        if best[0] > 0 && sampleCount - last[0] >= gapSamples[0] {
            last[0] = sampleCount
            lastKickAt = sampleCount
            held.removeAll { $0.strength < 0.85 }                            // the kick's own click
            emit(.kick, best[0])
        }
        if best[1] > 0 && sampleCount - last[1] >= gapSamples[1] {
            last[1] = sampleCount
            emit(.bass, best[1])
        }
        for v in 2...3 where best[v] > 0 && sampleCount - last[v] >= gapSamples[v] {
            last[v] = sampleCount
            if !(sampleCount - lastKickAt < holdSamples && best[v] < 0.85) {
                held.append((voice: v, at: sampleCount, strength: best[v]))
            }
        }
        if !held.isEmpty {
            for h in held where sampleCount - h.at >= holdSamples {
                if let kind = BeatKind(rawValue: h.voice) { emit(kind, h.strength) }
            }
            held.removeAll { sampleCount - $0.at >= holdSamples }
        }
    }
}

/// Hann 2048, FFT every 10 ms, 12 log bands 40 Hz - 12 kHz grouped into four voices
/// (kick/sub, bass, mids/snare, upper percussion), each with its own adaptive transient detector.
/// Same constants as Taeem. An automatic gain in front keeps quiet playback just as lively.
final class BeatAnalyzer {
    static let n = 2048
    private let n = BeatAnalyzer.n
    private let bandCount = 12
    private let sampleRate: Double
    private let hop: Int

    private var ring = [Double](repeating: 0, count: BeatAnalyzer.n)
    private var head = 0, filled = 0, since = 0
    private var sampleCount: Int64 = 0
    private var re = [Double](repeating: 0, count: BeatAnalyzer.n)
    private var im = [Double](repeating: 0, count: BeatAnalyzer.n)
    private let hann: [Double]
    private let cosT: [Double]
    private let sinT: [Double]
    private let bitrev: [Int]
    private let binBand: [Int]
    private let specBin: [Int]
    private let binPitch: [Int]                 // pitch class of each bin (-1: outside 200 Hz - 2.5 kHz)
    /// (Kept across restarts of the sound tap, which happen when the piano wakes: the song's key is not
    /// forgotten and found again from nothing.)
    private static var chroma = [Double](repeating: 0, count: 12)
    private var chroma: [Double] {
        get { BeatAnalyzer.chroma }
        set { BeatAnalyzer.chroma = newValue }
    }

    private var previousBands = [Double](repeating: 0, count: 12)
    private var energy = [Double](repeating: 0, count: 12)
    private var bandMean = [Double](repeating: 0, count: 4)
    private var bandDev = [Double](repeating: 0, count: 4)
    private var bandPeak = [Double](repeating: 0, count: 4)
    private var bandEnvelope = [Double](repeating: 0, count: 4)
    private var bandPrev = [Double](repeating: 0, count: 4)
    private var groupFlux = [Double](repeating: 0, count: 4)
    private var groupPower = [Double](repeating: 0, count: 4)
    private var voiceSample = [Int64](repeating: 0, count: 4)
    private var pressure = 0.0, magnet = 0.0, fastLevel = 0.0, slowLevel = 0.0
    private var primed = false

    private var specEnergy = [Double](repeating: 0, count: AudioFrame.specCount)
    private var specPeak = [Double](repeating: -60, count: AudioFrame.specCount)
    private var spec = [Double](repeating: 0, count: AudioFrame.specCount)

    // Loudness normalisation: the signal is brought to a steady level before anything is measured, so
    // every threshold below is relative. System volume, track mastering and quiet passages hardly matter.
    private var meanSquare = 1e-8                // starts empty: the first second rises to the real level
    private var normGain = 1.0
    private let msAttack: Double, msRelease: Double, gainGlide: Double
    private(set) var rawSilent = true            // the actual signal is below -60 dBFS: no beats at all

    private(set) var level: Float = 0
    var onEvent: ((BeatEvent) -> Void)?

    private let outLock = NSLock()
    private var outFrame = AudioFrame()
    private var outStamp: Double = 0
    private var bank: FilterBank
    private var fast: FastOnsets
    private var bankCount = 0
    private var outBank = [Double](repeating: 0, count: FilterBank.count + 1)
    private var outBankStamp: Double = 0

    init(sampleRate: Float) {
        let rate = Double(sampleRate)
        self.sampleRate = rate
        bank = FilterBank(rate: rate)
        fast = FastOnsets(rate: rate)
        hop = max(80, Int(rate) / 100)
        msAttack = 1 - exp(-1 / (rate * 0.3))           // louder: follow within ~0.3 s
        msRelease = 1 - exp(-1 / (rate * 3.0))          // quieter: follow over ~3 s (a breakdown stays a breakdown)
        gainGlide = 1 - exp(-1 / (rate * 0.05))
        let n = BeatAnalyzer.n
        hann = (0..<n).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n - 1)) }
        cosT = (0..<(n / 2)).map { cos(2 * Double.pi * Double($0) / Double(n)) }
        sinT = (0..<(n / 2)).map { sin(2 * Double.pi * Double($0) / Double(n)) }
        var br = [Int](repeating: 0, count: n)
        let bits = Int(log2(Double(n)))
        for i in 0..<n {
            var x = i, r = 0
            for _ in 0..<bits { r = (r << 1) | (x & 1); x >>= 1 }
            br[i] = r
        }
        bitrev = br
        var bb = [Int](repeating: -1, count: n / 2)
        var sb = [Int](repeating: -1, count: n / 2)
        let specLo = 45.0, specHi = 14000.0
        for i in 0..<(n / 2) {
            let hz = Double(i) * rate / Double(n)
            if hz >= 40 && hz <= 12000 {
                bb[i] = min(11, Int(12 * log(hz / 40) / log(12000.0 / 40)))
            }
            if hz >= specLo && hz <= specHi {
                sb[i] = min(AudioFrame.specCount - 1, Int(Double(AudioFrame.specCount) * log(hz / specLo) / log(specHi / specLo)))
            }
        }
        binBand = bb
        specBin = sb
        binPitch = (0..<(n / 2)).map { i in
            let hz = Double(i) * rate / Double(n)
            guard hz >= 200, hz <= 2500 else { return -1 }
            let midi = Int((12 * log2(hz / 440) + 69).rounded())
            return ((midi % 12) + 12) % 12
        }
    }

    /// One event per hit, whichever detector sees it first.
    private var lastEmit = [Int64](repeating: -1_000_000, count: 4)
    private func emit(_ kind: BeatKind, _ strength: Double) {
        let v = kind.rawValue
        let gap = Int64(sampleRate * [0.105, 0.090, 0.075, 0.055][v] * 0.8)
        guard !rawSilent, sampleCount - lastEmit[v] >= gap else { return }
        lastEmit[v] = sampleCount
        onEvent?(BeatEvent(t: CACurrentMediaTime(), kind: kind, strength: Float(strength)))
    }

    func read() -> AudioFrame {
        outLock.lock(); defer { outLock.unlock() }
        let now = CACurrentMediaTime()
        var f = now - outStamp < 0.15 ? outFrame : AudioFrame()
        if now - outBankStamp < 0.15 {
            f.kickEnv = CGFloat(outBank[0])
            f.bandEnv = (0..<FilterBank.count).map { CGFloat(outBank[$0 + 1]) }
        }
        return f
    }

    func push(_ input: Float) {
        let x = Double(input)
        let sq = x * x
        meanSquare += (sq - meanSquare) * (sq > meanSquare ? msAttack : msRelease)
        let loud = sqrt(meanSquare)
        rawSilent = loud < 1e-3
        if !rawSilent {
            let target = min(40, max(0.05, 0.12 / loud))   // aim for one steady level whatever comes in
            normGain += (target - normGain) * gainGlide
        }
        let v = max(-4, min(4, x * normGain))
        bank.push(v)
        bankCount += 1
        if bankCount >= FastOnsets.hop {
            bankCount = 0
            fast.update(bank.env, sampleCount: sampleCount) { kind, strength in
                emit(kind, strength)
            }
        }
        ring[head] = v
        head = (head + 1) & (n - 1)
        filled = min(n, filled + 1)
        sampleCount += 1
        since += 1
        if since < hop || filled < n { return }
        since = 0
        analyze()
    }

    private func fft() {
        for i in 0..<n {
            let j = bitrev[i]
            if j > i { re.swapAt(i, j); im.swapAt(i, j) }
        }
        var size = 2
        while size <= n {
            let half = size / 2
            let step = n / size
            var start = 0
            while start < n {
                var k = 0
                for j in start..<(start + half) {
                    let wr = cosT[k], wi = -sinT[k]
                    let tr = re[j + half] * wr - im[j + half] * wi
                    let ti = re[j + half] * wi + im[j + half] * wr
                    re[j + half] = re[j] - tr
                    im[j + half] = im[j] - ti
                    re[j] += tr
                    im[j] += ti
                    k += step
                }
                start += size
            }
            size <<= 1
        }
    }

    private func analyze() {
        var squares = 0.0
        for i in 0..<n {
            let s = ring[(head + i) & (n - 1)]
            squares += s * s
            re[i] = s * hann[i]
            im[i] = 0
        }
        let rms = sqrt(squares / Double(n))
        fft()

        for b in 0..<bandCount { energy[b] = 0 }
        for b in 0..<AudioFrame.specCount { specEnergy[b] = 0 }
        for i in 1..<(n / 2) {
            let p = re[i] * re[i] + im[i] * im[i]
            let b = binBand[i]
            if b >= 0 { energy[b] += p }
            let s = specBin[i]
            if s >= 0 { specEnergy[s] += p }
        }

        for v in 0..<4 { groupFlux[v] = 0; groupPower[v] = 0 }
        for band in 0..<bandCount {
            let voice = band < 3 ? 0 : band < 5 ? 1 : band < 8 ? 2 : 3
            let amplitude = sqrt(energy[band]) * 4 / Double(n)
            let compressed = log(1 + amplitude * 120)
            groupFlux[voice] += max(0, compressed - previousBands[band])
            groupPower[voice] += amplitude * amplitude
            previousBands[band] = compressed
        }

        // Visual spectrum for the cloud: each band relative to its own recent peak.
        for b in 0..<AudioFrame.specCount {
            let amp = sqrt(specEnergy[b]) * 4 / Double(n)
            let db = 20 * log10(amp + 1e-7)
            var target = 0.0
            if rms > 0.0015 {
                specPeak[b] = max(db, specPeak[b] - 0.04)
                target = clamp01((db - (specPeak[b] - 34)) / 34)
                target *= target
            }
            spec[b] += (target - spec[b]) * (target > spec[b] ? 0.6 : 0.14)
        }

        let raw = pow(clamp01((rms - 0.0015) / 0.24), 0.65)
        if !primed {
            fastLevel = rms; slowLevel = rms
            for v in 0..<4 { bandPrev[v] = sqrt(groupPower[v]); bandPeak[v] = bandPrev[v]; bandDev[v] = 0.018 }
            primed = true
            return
        }
        fastLevel += (rms - fastLevel) * (rms > fastLevel ? 0.60 : 0.32)
        slowLevel += (rms - slowLevel) * 0.012
        let drop = clamp01((slowLevel - fastLevel) / max(0.008, slowLevel) * 2.0)
        pressure += (raw - pressure) * (raw > pressure ? 0.62 : 0.22)
        level = Float(pressure)

        let now = CACurrentMediaTime()
        var activity = 0.0, accent = 0.0
        let floors = [0.0028, 0.0022, 0.0017, 0.0012]
        let gaps = [0.105, 0.090, 0.075, 0.055]
        for v in 0..<4 {
            let amp = sqrt(groupPower[v])
            bandPeak[v] = max(amp, max(0.007, bandPeak[v] * 0.997))
            let relative = clamp01(amp / max(0.012, bandPeak[v]))
            let flux = groupFlux[v] / (v == 1 ? 2 : v == 3 ? 4 : 3)
            let rise = max(0, log(1 + amp * 100) - log(1 + bandPrev[v] * 100))
            let score = 0.72 * flux + 0.28 * rise
            let threshold = max(0.014, bandMean[v] + max(0.012, bandDev[v] * 1.45))
            let floor = floors[v]
            let gapSamples = Int64(sampleRate * gaps[v])
            let spaced = voiceSample[v] == 0 || sampleCount - voiceSample[v] >= gapSamples
            let hit = rms > 0.0025 && amp > floor && relative > 0.08 && score > threshold
                && amp >= bandPrev[v] * 0.96 && spaced
            if hit {
                let ratio = score / threshold
                let strength = clamp01(0.18 + 0.43 * log(max(1, ratio)) + 0.30 * sqrt(relative))
                voiceSample[v] = sampleCount
                accent = max(accent, strength)
                // The fast detector usually fires first (no FFT window to fill). If it missed this hit,
                // this one still counts, so nothing the music does is lost.
                if let kind = BeatKind(rawValue: v) { emit(kind, strength) }
            }
            let target = amp > floor ? pow(relative, 0.8) * clamp01((amp - floor) / max(floor, 0.004)) : 0
            bandEnvelope[v] += (target - bandEnvelope[v]) * (target > bandEnvelope[v] ? 0.72 : 0.12)
            activity = max(activity, bandEnvelope[v])
            bandMean[v] += (score - bandMean[v]) * 0.025
            bandDev[v] += (abs(score - bandMean[v]) - bandDev[v]) * 0.035
            bandPrev[v] = amp
        }
        let gapPull = max(drop, 0.75 * (1 - activity)) * (1 - 0.8 * accent)
        let targetPull = clamp01(gapPull + (rms < 0.0025 ? 0.5 : 0))
        magnet += (targetPull - magnet) * (targetPull > magnet ? 0.36 : 0.58)

        // The notes being played: spectral peaks folded into twelve pitch classes, averaged over ~6 s
        // (enough to find the song's key; the beats do not use it).
        if rms > 0.002 {
            var frameChroma = [Double](repeating: 0, count: 12)
            var total = 0.0
            for i in 2..<(n / 2 - 1) where binPitch[i] >= 0 {
                let p = re[i] * re[i] + im[i] * im[i]
                let pl = re[i - 1] * re[i - 1] + im[i - 1] * im[i - 1]
                let pr = re[i + 1] * re[i + 1] + im[i + 1] * im[i + 1]
                guard p > pl, p >= pr else { continue }             // peaks only
                let m = sqrt(p)
                frameChroma[binPitch[i]] += m
                total += m
            }
            if total > 0 {
                // ~4 s of memory: long enough for a key, short enough to follow a new song
                var ch = chroma
                for c in 0..<12 { ch[c] += (frameChroma[c] / total - ch[c]) * 0.0025 }
                chroma = ch
            }
        }

        var f = AudioFrame()
        f.chroma = chroma
        f.loudness = rawSilent ? 0 : sqrt(meanSquare)
        f.env = bandEnvelope.map { CGFloat($0) }
        f.magnet = CGFloat(magnet)
        f.level = CGFloat(pressure)
        f.spec = spec.map { CGFloat($0) }
        outLock.lock()
        outFrame = f
        outStamp = now
        outLock.unlock()
    }
}

// MARK: - System audio capture (Core Audio tap, macOS 14.2+)

final class SystemAudioTap {
    private var tapID = noAudioObject
    private var aggID = noAudioObject
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "docktave.audio", qos: .userInteractive)
    private var analyzer: BeatAnalyzer?
    /// Leave this app's own sound (the piano) out of what is heard. Set before start().
    var excludeSelf = false
    private var channels = 2
    private var interleaved = true
    private(set) var running = false

    // counters, for diagnostics
    private(set) var callbacks = 0
    private(set) var framesSeen = 0
    private(set) var peak: Float = 0
    private(set) var onsetCounts = [Int](repeating: 0, count: 4)
    private(set) var lastError = "none"
    var totalOnsets: Int { onsetCounts.reduce(0, +) }

    func summary() -> String {
        let c = onsetCounts
        return "callbacks=\(callbacks) frames=\(framesSeen) peak=\(String(format: "%.5f", Double(peak))) onsets(kick/bass/snare/hat)=\(c[0])/\(c[1])/\(c[2])/\(c[3]) format=\(channels)ch interleaved=\(interleaved) lastError=\(lastError)"
    }

    var onEvent: ((BeatEvent) -> Void)?
    var level: Float { analyzer?.level ?? 0 }
    func read() -> AudioFrame { analyzer?.read() ?? AudioFrame() }
    /// Something is actually playing (above -60 dBFS), whatever the volume.
    var hearsSound: Bool { analyzer.map { !$0.rawSilent } ?? false }

    static func defaultOutputDevice() -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = noAudioObject
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return (err == noErr && id != noAudioObject) ? id : nil
    }

    static func deviceUID(_ dev: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, $0)
        }
        guard err == noErr, let u = uid else { return nil }
        return u.takeRetainedValue() as String
    }

    static func outputIsBluetooth() -> Bool {
        guard let dev = defaultOutputDevice() else { return false }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var t: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &t) == noErr else { return false }
        return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
    }

    /// This app's audio process object (it exists once the app has made any sound, e.g. the piano started).
    static func ownProcessObject() -> AudioObjectID? {
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                             UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return err == noErr && obj != kAudioObjectUnknown ? obj : nil
    }

    /// Returns nil on success, otherwise a readable error.
    func start() -> String? {
        let e = startInner()
        lastError = e ?? "none"
        return e
    }

    private func startInner() -> String? {
        guard !running else { return nil }
        callbacks = 0
        framesSeen = 0
        peak = 0
        onsetCounts = [0, 0, 0, 0]
        guard let outDev = SystemAudioTap.defaultOutputDevice(),
              let outUID = SystemAudioTap.deviceUID(outDev) else { return "No audio output device was found." }

        // Our own sound (the keys' piano) is not part of the music: leave this process out.
        // (Only once the piano has been played: until then the tap is the plain one, everything the Mac plays.)
        let own: [AudioObjectID] = excludeSelf ? (SystemAudioTap.ownProcessObject().map { [$0] } ?? []) : []
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: own)
        desc.uuid = UUID()
        desc.muteBehavior = .unmuted

        var err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr else { return "Could not create the audio tap (error \(err))." }

        let aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Docktave",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]]
        ]
        err = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &aggID)
        guard err == noErr else { cleanup(); return "Could not create the capture device (error \(err))." }

        var asbd = AudioStreamBasicDescription()
        var fAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                               mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
        var fSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        err = AudioObjectGetPropertyData(tapID, &fAddr, 0, nil, &fSize, &asbd)
        guard err == noErr, asbd.mSampleRate > 0 else { cleanup(); return "Could not read the audio format (error \(err))." }
        channels = max(1, Int(asbd.mChannelsPerFrame))
        interleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0

        let an = BeatAnalyzer(sampleRate: Float(asbd.mSampleRate))
        an.onEvent = { [weak self] e in
            self?.onsetCounts[e.kind.rawValue] += 1
            self?.onEvent?(e)
        }
        analyzer = an

        var pid: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&pid, aggID, queue) { [weak self] _, inInput, _, _, _ in
            self?.handle(inInput)
        }
        guard err == noErr, let p = pid else { cleanup(); return "Could not start listening (error \(err))." }
        procID = p
        err = AudioDeviceStart(aggID, p)
        guard err == noErr else { stop(); return "Could not start the capture (error \(err))." }
        running = true
        return nil
    }

    private func handle(_ list: UnsafePointer<AudioBufferList>) {
        guard let an = analyzer else { return }
        callbacks += 1
        var pk: Float = 0
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        if interleaved {
            guard let first = abl.first, let data = first.mData else { return }
            let ch = channels
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * ch)
            framesSeen += frames
            let p = data.assumingMemoryBound(to: Float.self)
            for f in 0..<frames {
                var s: Float = 0
                for c in 0..<ch { s += p[f * ch + c] }
                let m = s / Float(ch)
                pk = max(pk, abs(m))
                an.push(m)
            }
        } else {
            guard let first = abl.first else { return }
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            framesSeen += frames
            let count = abl.count
            for f in 0..<frames {
                var s: Float = 0
                var used: Float = 0
                for c in 0..<count {
                    if let d = abl[c].mData {
                        s += d.assumingMemoryBound(to: Float.self)[f]
                        used += 1
                    }
                }
                let m = used > 0 ? s / used : 0
                pk = max(pk, abs(m))
                an.push(m)
            }
        }
        if pk > peak { peak = pk }
    }

    func stop() {
        if let p = procID, aggID != noAudioObject {
            AudioDeviceStop(aggID, p)
            AudioDeviceDestroyIOProcID(aggID, p)
        }
        procID = nil
        cleanup()
        analyzer = nil
        running = false
    }

    private func cleanup() {
        if aggID != noAudioObject { AudioHardwareDestroyAggregateDevice(aggID); aggID = noAudioObject }
        if tapID != noAudioObject { AudioHardwareDestroyProcessTap(tapID); tapID = noAudioObject }
    }
}

// MARK: - Blocks the real Dock from popping up while music mode is on

var dockGuardTap: CFMachPort?
var dockGuardSource: CFRunLoopSource?
var dockGuardLimit: CGFloat = 0
var dockGuardMinX: CGFloat = 0
var dockGuardMaxX: CGFloat = 0

func dockGuardCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
                       _ refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let t = dockGuardTap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    let loc = event.location
    if loc.y > dockGuardLimit && loc.x >= dockGuardMinX && loc.x < dockGuardMaxX {
        let fixed = CGPoint(x: loc.x, y: dockGuardLimit)
        event.location = fixed
        CGWarpMouseCursorPosition(fixed)
    }
    return Unmanaged.passUnretained(event)
}

enum DockGuard {
    private static func bit(_ t: CGEventType) -> CGEventMask { CGEventMask(1) << CGEventMask(t.rawValue) }

    /// Keeps the pointer a few points away from the bottom edge, so the real (hidden) Dock never opens.
    static func start() -> Bool {
        if dockGuardTap != nil { return true }
        let b = CGDisplayBounds(CGMainDisplayID())
        dockGuardLimit = b.maxY - 4
        dockGuardMinX = b.minX
        dockGuardMaxX = b.maxX
        let mask = bit(.mouseMoved) | bit(.leftMouseDragged) | bit(.rightMouseDragged) | bit(.otherMouseDragged)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: dockGuardCallback, userInfo: nil) else { return false }
        dockGuardTap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        dockGuardSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        // Remove the short input freeze macOS adds after moving the cursor from code (if the call exists).
        typealias SuppressFn = @convention(c) (Double) -> Int32
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSetLocalEventsSuppressionInterval") {
            _ = unsafeBitCast(sym, to: SuppressFn.self)(0)
        }
        return true
    }

    static func stop() {
        if let t = dockGuardTap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = dockGuardSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        dockGuardTap = nil
        dockGuardSource = nil
    }
}



// MARK: - Playing on the Dock: the number keys are piano keys

/// A sound to play: an instrument (a family: keys, drums, guitar…) and one of its kinds.
struct Sound: Hashable {
    var family: Int
    var kind: Int
}

/// The band: General MIDI sounds from macOS's own sound bank, through a small audio engine.
/// O and P step through the instruments, [ and ] through the kinds of the current one (all remembered).
///
/// Every sound in use has a sampler of its own, loaded once and never changed: the one being played, and
/// the ones the loops were recorded with (a loop keeps its sound whatever is chosen afterwards). So
/// choosing another sound never touches a sound that is playing.
final class Piano {
    struct Kind {
        let name: String
        let program: UInt8
        var shift: Int = 0                 // semitones (a bass plays two octaves down, say)
        var drums: [UInt8]? = nil          // a drum kit: the ten keys' drums (then the song's key does not matter)
    }
    struct Family {
        let name: String
        let hue: CGFloat
        let kinds: [Kind]
        /// A short phrase that shows the instrument off: (when, key 0…9, how long), in seconds.
        let demo: [(Double, Int, Double)]
    }

    // kick, snare, clap, closed hat, open hat, low tom, mid tom, high tom, crash, ride
    private static let kit: [UInt8] = [36, 38, 39, 42, 46, 45, 47, 50, 49, 51]
    static let families: [Family] = [
        Family(name: "Keys", hue: 0.10, kinds: [
            Kind(name: "Grand piano", program: 0), Kind(name: "Electric piano", program: 4),
            Kind(name: "Harpsichord", program: 6), Kind(name: "Clavinet", program: 7),
            Kind(name: "Organ", program: 16), Kind(name: "Accordion", program: 21)],
            demo: [(0, 0, 0.12), (0.1, 2, 0.12), (0.2, 4, 0.12), (0.3, 7, 0.5), (0.3, 4, 0.5), (0.3, 2, 0.5)]),
        Family(name: "Drums", hue: 0.0, kinds: [
            Kind(name: "Drum kit", program: 0, drums: kit), Kind(name: "Room kit", program: 8, drums: kit),
            Kind(name: "Power kit", program: 16, drums: kit), Kind(name: "Electronic kit", program: 24, drums: kit),
            Kind(name: "808", program: 25, drums: kit), Kind(name: "Jazz kit", program: 32, drums: kit),
            Kind(name: "Brushes", program: 40, drums: kit),
            // hand drums: bongos, congas, timbales, cowbell, tambourine, shaker
            Kind(name: "Bongos and congas", program: 0, drums: [61, 60, 64, 63, 62, 66, 65, 56, 54, 70]),
            // small percussion: claves, wood blocks, agogo, cabasa, guiro, triangle, whistle
            Kind(name: "Percussion", program: 0, drums: [75, 77, 76, 68, 67, 69, 73, 81, 80, 71])],
            demo: [(0, 0, 0.08), (0.14, 3, 0.06), (0.28, 1, 0.08), (0.42, 7, 0.06), (0.5, 6, 0.06), (0.58, 5, 0.06),
                   (0.72, 0, 0.08), (0.72, 8, 0.3)]),
        Family(name: "Guitar", hue: 0.07, kinds: [
            Kind(name: "Nylon guitar", program: 24, shift: -12), Kind(name: "Steel guitar", program: 25, shift: -12),
            Kind(name: "Electric guitar", program: 27, shift: -12), Kind(name: "Overdrive", program: 29, shift: -12),
            Kind(name: "Harp", program: 46), Kind(name: "Banjo", program: 105, shift: -12)],
            demo: [(0, 0, 0.6), (0.07, 2, 0.6), (0.14, 4, 0.6), (0.21, 7, 0.6), (0.28, 9, 0.6)]),
        Family(name: "Bass", hue: 0.75, kinds: [
            Kind(name: "Finger bass", program: 33, shift: -24), Kind(name: "Upright bass", program: 32, shift: -24),
            Kind(name: "Slap bass", program: 36, shift: -24), Kind(name: "Synth bass", program: 38, shift: -24)],
            demo: [(0, 0, 0.16), (0.2, 0, 0.1), (0.32, 4, 0.14), (0.48, 6, 0.1), (0.6, 7, 0.4)]),
        Family(name: "Mallets", hue: 0.48, kinds: [
            Kind(name: "Vibraphone", program: 11), Kind(name: "Marimba", program: 12),
            Kind(name: "Kalimba", program: 108), Kind(name: "Steel drums", program: 114),
            Kind(name: "Music box", program: 10), Kind(name: "Bells", program: 14)],
            demo: [(0, 7, 0.1), (0.09, 4, 0.1), (0.18, 2, 0.1), (0.27, 4, 0.1), (0.36, 7, 0.1), (0.45, 9, 0.6)]),
        Family(name: "Orchestra", hue: 0.33, kinds: [
            Kind(name: "Strings", program: 48), Kind(name: "Pizzicato", program: 45),
            Kind(name: "Violin", program: 40), Kind(name: "Cello", program: 42, shift: -12),
            Kind(name: "Brass", program: 61), Kind(name: "Flute", program: 73, shift: 12),
            Kind(name: "Choir", program: 52)],
            demo: [(0, 0, 0.9), (0, 2, 0.9), (0, 4, 0.9), (0.45, 7, 0.5)]),
        Family(name: "Synth", hue: 0.86, kinds: [
            Kind(name: "Square lead", program: 80), Kind(name: "Saw lead", program: 81),
            Kind(name: "Poly synth", program: 90), Kind(name: "Warm pad", program: 89),
            Kind(name: "Crystal", program: 98)],
            demo: [(0, 0, 0.07), (0.08, 4, 0.07), (0.16, 7, 0.07), (0.24, 4, 0.07), (0.32, 0, 0.07), (0.4, 4, 0.07),
                   (0.48, 7, 0.07), (0.56, 9, 0.35)]),
    ]

    static func kind(_ s: Sound) -> Kind { families[s.family].kinds[s.kind] }

    /// Each sound's colour (the wave through the liquid when it is chosen): its instrument's hue, a little
    /// further round for each kind.
    static func color(_ s: Sound) -> (CGFloat, CGFloat, CGFloat) {
        let f = families[s.family]
        var h = f.hue + 0.035 * CGFloat(s.kind)
        h -= h.rounded(.down)
        let c = NSColor(hue: h, saturation: 0.72, brightness: 1, alpha: 1).usingColorSpace(.sRGB) ?? .white
        return (c.redComponent, c.greenComponent, c.blueComponent)
    }
    var color: (CGFloat, CGFloat, CGFloat) { Piano.color(current) }

    /// The note a key plays with a sound: from the song's scale (moved by the sound's octave), or its drum.
    static func note(key: Int, scale: [UInt8], sound: Sound) -> UInt8 {
        let k = kind(sound)
        if let d = k.drums { return d[min(max(0, key), d.count - 1)] }
        let n = Int(scale[min(max(0, key), scale.count - 1)]) + k.shift
        return UInt8(min(120, max(12, n)))
    }

    // the choice (remembered): the instrument, and the kind last used of each
    private var kinds: [Int]
    private(set) var current: Sound

    private func remember() {
        UserDefaults.standard.set(current.family, forKey: "soundFamily")
        UserDefaults.standard.set(kinds, forKey: "soundKinds")
    }
    /// The next (+1) or previous (−1) kind of this instrument.
    func stepKind(_ d: Int) {
        let n = Piano.families[current.family].kinds.count
        current.kind = ((current.kind + d) % n + n) % n
        kinds[current.family] = current.kind
        remember()
        _ = slot(for: current)
    }
    /// The next (+1) or previous (−1) instrument, at the kind last used of it.
    func stepFamily(_ d: Int) {
        let n = Piano.families.count
        let f = ((current.family + d) % n + n) % n
        current = Sound(family: f, kind: kinds[f])
        remember()
        _ = slot(for: current)
    }

    // MARK: the engine

    private let engine = AVAudioEngine()
    private let mix = AVAudioMixerNode()
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private final class Slot {
        let sampler = AVAudioUnitSampler()
        var sound: Sound?
        var loaded = false
    }
    private var slots: [Slot] = []
    private static let slotCount = 14          // the one being played, ten loops, and room to spare
    private(set) var ready = false
    private var changeObserver: NSObjectProtocol?
    /// The sounds that must stay loaded (the loops'): asked when a sampler is needed for a new sound.
    var soundsInUse: (() -> Set<Sound>)?
    private static let bank = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")

    init() {
        let d = UserDefaults.standard
        var k = (d.array(forKey: "soundKinds") as? [Int]) ?? []
        while k.count < Piano.families.count { k.append(0) }
        for i in 0..<Piano.families.count { k[i] = min(max(0, k[i]), Piano.families[i].kinds.count - 1) }
        kinds = k
        let f = min(max(0, d.integer(forKey: "soundFamily")), Piano.families.count - 1)
        current = Sound(family: f, kind: k[f])

        engine.attach(mix)
        engine.attach(limiter)
        for _ in 0..<Piano.slotCount {
            let s = Slot()
            engine.attach(s.sampler)
            engine.connect(s.sampler, to: mix, format: nil)          // (a mixer: its next free input)
            slots.append(s)
        }
        engine.connect(mix, to: limiter, format: nil)
        engine.connect(limiter, to: engine.mainMixerNode, format: nil)
        applyVolume()
        _ = slot(for: current)
        // When the output changes (headphones, another device…) the engine is reset, and the samplers lose
        // their sounds: start again and load them back.
        changeObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                object: engine, queue: .main) { [weak self] _ in
            guard let self = self, self.ready else { return }
            self.ready = false
            self.start()
        }
    }

    /// Load a slot's sound into its sampler (here and now, on the main thread).
    private func load(_ slot: Slot) {
        guard let sound = slot.sound else { return }
        let k = Piano.kind(sound)
        do {
            // (0x79: the General MIDI melodic bank; 0x78: the drum kits)
            try slot.sampler.loadSoundBankInstrument(at: Piano.bank, program: k.program,
                                                     bankMSB: k.drums != nil ? 0x78 : 0x79, bankLSB: 0)
            slot.loaded = true
        } catch {
            slot.loaded = false
            Trace.note("sound: \(k.name) could not be loaded: \(error.localizedDescription)")
        }
        slot.sampler.overallGain = gain
    }

    /// The sampler that holds this sound: the one that has it, or a free one, loaded with it now.
    private func slot(for sound: Sound) -> Slot? {
        if let s = slots.first(where: { $0.sound == sound }) {
            if !s.loaded { load(s) }
            return s
        }
        var keep = soundsInUse?() ?? []
        keep.insert(current)
        guard let s = slots.first(where: { $0.sound == nil }) ?? slots.first(where: { !keep.contains($0.sound!) }) else {
            Trace.note("sound: no free sampler for \(Piano.kind(sound).name)")
            return nil
        }
        s.sampler.sendController(123, withValue: 0, onChannel: 0)
        s.sound = sound
        s.loaded = false
        load(s)
        Trace.note("sound: \(Piano.families[sound.family].name) / \(Piano.kind(sound).name)\(s.loaded ? "" : " (not loaded)")")
        return s
    }

    func start() {
        if !engine.isRunning {
            engine.prepare()
            guard (try? engine.start()) != nil else { ready = false; Trace.note("sound: the engine did not start"); return }
            // Loaded again now that the engine runs: a sound loaded before the start can be lost when the
            // engine settles its formats (every sampler then played the same plain tone).
            for s in slots where s.sound != nil { load(s) }
        }
        ready = true
    }

    func stop() {
        for s in slots { s.sampler.sendController(123, withValue: 0, onChannel: 0) }     // all notes off
        engine.stop()
        ready = false
    }

    /// The volume, set by hand with + and minus (remembered): 0…1 in sixteenths.
    private(set) var volume: Float = {
        let v = UserDefaults.standard.object(forKey: "pianoVolume") as? Float
        return min(1, max(0, v ?? 0.7))
    }()
    /// Sixteen steps, like macOS's own volume: one per press, and one per repeat while the key is held
    /// (at the keyboard's own repeat rate, as the system's volume keys do).
    func changeVolume(_ d: Int) {
        let steps = (volume * 16).rounded() + Float(d)
        setVolume(steps / 16)
    }
    func setVolume(_ v: Float) {
        volume = min(1, max(0, v))
        UserDefaults.standard.set(volume, forKey: "pianoVolume")
        applyVolume()
    }
    /// The gain for the volume: even steps in loudness from quiet (−24 dB) to the sampler's most (+12 dB),
    /// and over the top third the limiter pushes it further (up to +14 dB more, held under full scale: as
    /// loud and dense as the Mac's output allows, without distortion). Off at zero.
    private var gain: Float { volume <= 0.001 ? -90 : min(12, -24 + 54 * volume) }
    private var push: Float { max(0, (volume - 0.66) / 0.34) * 14 }
    private func applyVolume() {
        for s in slots { s.sampler.overallGain = gain }
        AudioUnitSetParameter(limiter.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, push, 0)
    }

    func noteOn(_ note: UInt8, sound: Sound, velocity: UInt8 = 96) {
        guard ready, let s = slot(for: sound) else { return }
        // louder on the loud end: the sounds' own forte layer (brighter, fuller)
        let v = min(127, Int(Float(velocity) * (0.85 + 0.45 * volume)))
        s.sampler.startNote(note, withVelocity: UInt8(v), onChannel: 0)
    }
    func noteOff(_ note: UInt8, sound: Sound) {
        guard ready, let s = slots.first(where: { $0.sound == sound }) else { return }
        s.sampler.stopNote(note, onChannel: 0)
    }
}

/// The song's key, from its pitch-class profile (Krumhansl–Kessler), or nil while unsure.
enum KeyFinder {
    private static let major: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private static let minor: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    static func find(_ chroma: [Double]) -> (tonic: Int, minor: Bool)? {
        guard chroma.count == 12, chroma.reduce(0, +) > 0.2 else { return nil }
        func corr(_ a: [Double], _ b: [Double]) -> Double {
            let ma = a.reduce(0, +) / 12, mb = b.reduce(0, +) / 12
            var n = 0.0, da = 0.0, db = 0.0
            for i in 0..<12 { n += (a[i] - ma) * (b[i] - mb); da += (a[i] - ma) * (a[i] - ma); db += (b[i] - mb) * (b[i] - mb) }
            return n / max(1e-9, sqrt(da * db))
        }
        var all: [(score: Double, tonic: Int, minor: Bool)] = []
        for tonic in 0..<12 {
            for (isMinor, profile) in [(false, major), (true, minor)] {
                let rotated = (0..<12).map { profile[($0 - tonic + 12) % 12] }
                all.append((corr(chroma, rotated), tonic, isMinor))
            }
        }
        all.sort { $0.score > $1.score }
        let best = all[0], second = all[1]
        guard best.score > 0.4 else { return nil }
        // A major key and its relative minor (C major, A minor) use the very same notes: when those two are
        // the closest, the notes are known for sure even if which of them is the tonic is not.
        let relative = best.minor != second.minor &&
            (best.minor ? (best.tonic + 3) % 12 == second.tonic : (best.tonic + 9) % 12 == second.tonic)
        return relative || best.score - second.score > 0.015 ? (best.tonic, best.minor) : nil
    }

    /// Ten notes (keys 1…9, 0) up the song's scale from its tonic near middle C: do re mi fa sol la ti do re mi
    /// in a major key (and the natural minor scale in a minor one).
    static func notes(tonic: Int, minor: Bool) -> [UInt8] {
        let steps = minor ? [0, 2, 3, 5, 7, 8, 10] : [0, 2, 4, 5, 7, 9, 11]
        let root = 60 + (tonic > 6 ? tonic - 12 : tonic)
        return (0..<10).map { UInt8(root + 12 * ($0 / 7) + steps[$0 % 7]) }
    }
}

/// The number keys, caught only while the music mode is on and the pointer is on the Dock: there they
/// play (and do not reach the app in front); anywhere else the keyboard is left alone.
final class KeyCatcher {
    /// key index 0…9 (keys 1…9, then 0), down or up
    var onKey: ((Int, Bool) -> Void)?
    /// ] (1) or [ (−1): another kind of the instrument. quiet: \ is held (no taste of the sound).
    var onSound: ((Int, Bool) -> Void)?
    /// P (1) or O (−1): another instrument. quiet: \ is held.
    var onInstrument: ((Int, Bool) -> Void)?
    /// R alone: end the recording going on (and play it)
    var onRecord: (() -> Void)?
    /// R held, and a number (0…9: keys 1…9, then 0): record into that loop
    var onRecordCell: ((Int) -> Void)?
    private var recordHeld = false, quietHeld = false
    private var recordDownAt: Double = 0, recordChord = false
    private var lastDigit: (code: Int64, key: Int, at: Double)?
    /// How long R has been held alone (no number with it), or nil.
    var recordHeldAlone: Double? { recordHeld && !recordChord ? CACurrentMediaTime() - recordDownAt : nil }
    private var chordKeys = Set<Int64>()         // numbers pressed with R: no note, and no note's end
    private static let quietKey: Int64 = 42                                       // \ (right of ])
    private static let instrumentKeys: [Int64: Int] = [31: -1, 35: 1]             // O and P
    /// − (−1) or + (+1): the piano's volume; pressed (true) or let go (false)
    var onVolume: ((Int, Bool) -> Void)?
    /// delete: stop (or start again) listening to the computer's sound
    var onListen: (() -> Void)?
    private static let volumeKeys: [Int64: Int] = [24: 1, 69: 1, 27: -1, 78: -1]   // = / +, keypad +, -, keypad −
    private static let recordKey: Int64 = 15
    private static let listenKey: Int64 = 51                                      // delete (backspace)
    private static let soundKeys: [Int64: Int] = [33: -1, 30: 1]                  // [ and ]
    var shouldCatch: (() -> Bool)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var held = Set<Int64>()             // keys whose press we took: their release is ours too

    private static let digitRow: [Int64: Int] = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8, 29: 9]
    private static let keypad: [Int64: Int] = [83: 0, 84: 1, 85: 2, 86: 3, 87: 4, 88: 5, 89: 6, 91: 7, 92: 8, 82: 9]

    func start() {
        guard tap == nil else { return }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: CGEventMask(mask),
                                        callback: { _, type, event, info in
            guard let info = info else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<KeyCatcher>.fromOpaque(info).takeUnretainedValue()
            return me.handle(type, event)
        }, userInfo: me) else {
            Trace.note("keys: no event tap (Accessibility permission?)")
            return
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil
        source = nil
        for code in held { if let k = KeyCatcher.digitRow[code] ?? KeyCatcher.keypad[code] { onKey?(k, false) } }
        held.removeAll()
        chordKeys.removeAll()
        recordHeld = false
        quietHeld = false
    }

    /// While the pointer is on the Dock (and the mode is on), no key reaches the app behind: the plain
    /// digits play, [ and ] change the sound, R records, + and minus set the volume, delete pauses the
    /// listening; every other key is
    /// simply held back.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let digit = KeyCatcher.digitRow[code] ?? KeyCatcher.keypad[code]
        if type == .keyUp {
            // A key whose press we took: its release is ours too (and ends its note).
            guard held.remove(code) != nil else { return Unmanaged.passUnretained(event) }
            if code == KeyCatcher.recordKey { recordHeld = false }
            if code == KeyCatcher.quietKey { quietHeld = false }
            if chordKeys.remove(code) != nil { return nil }
            if let k = digit { onKey?(k, false) }
            if let d = KeyCatcher.volumeKeys[code] { onVolume?(d, false) }
            return nil
        }
        if held.contains(code) {                                    // auto-repeat of a key we hold
            return nil                                              // (a held volume key glides by itself)
        }
        guard shouldCatch?() == true else { return Unmanaged.passUnretained(event) }
        held.insert(code)
        let plain = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
        guard plain else { return nil }
        if let k = digit {
            // With R held, the first number chooses the loop to record. Any number after it, R still down,
            // is already playing (people start playing before they have let go of R): a note, not another loop.
            if recordHeld && !recordChord { chordKeys.insert(code); recordChord = true; onRecordCell?(k) }
            else { lastDigit = (code, k, CACurrentMediaTime()); onKey?(k, true) }
        }
        else if let d = KeyCatcher.soundKeys[code] { onSound?(d, quietHeld) }
        else if let d = KeyCatcher.instrumentKeys[code] { onInstrument?(d, quietHeld) }
        else if code == KeyCatcher.quietKey { quietHeld = true }
        else if code == KeyCatcher.recordKey {
            recordHeld = true; recordChord = false; recordDownAt = CACurrentMediaTime()
            onRecord?()
            // The two keys pressed together, the number a hair first: still R + number (its note is taken back).
            if let l = lastDigit, held.contains(l.code), recordDownAt - l.at < 0.12 {
                onKey?(l.key, false)
                chordKeys.insert(l.code)
                recordChord = true
                onRecordCell?(l.key)
            }
            lastDigit = nil
        }
        else if let d = KeyCatcher.volumeKeys[code] { onVolume?(d, true) }
        else if code == KeyCatcher.listenKey { onListen?() }
        return nil
    }
}

/// While Docktave's own menu is open, the menu takes every click and scroll for itself (a click anywhere
/// else would just close it). This tap, running only then, hands the ones over our Dock to the Dock
/// instead: the menu stays open, and the Dock can be clicked and swiped as usual.
final class MouseCatcher {
    /// Is this point (Cocoa screen coordinates) on our Dock?
    var isOver: ((NSPoint) -> Bool)?
    var onDown: ((NSPoint) -> Void)?
    var onUp: ((NSPoint) -> Void)?
    var onScroll: ((NSEvent) -> Void)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var holding = false

    func start() {
        guard tap == nil else { return }
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .scrollWheel]
        var mask: CGEventMask = 0
        for t in types { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask,
                                        callback: { _, type, event, info in
            guard let info = info else { return Unmanaged.passUnretained(event) }
            return Unmanaged<MouseCatcher>.fromOpaque(info).takeUnretainedValue().handle(type, event)
        }, userInfo: me) else { return }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil
        source = nil
        if holding { holding = false; onUp?(NSEvent.mouseLocation) }   // never leave an icon pressed
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let p = NSEvent.mouseLocation
        switch type {
        case .leftMouseDown:
            guard isOver?(p) == true else { return Unmanaged.passUnretained(event) }
            holding = true
            onDown?(p)
            return nil
        case .leftMouseDragged:
            return holding ? nil : Unmanaged.passUnretained(event)
        case .leftMouseUp:
            guard holding else { return Unmanaged.passUnretained(event) }
            holding = false
            onUp?(p)
            return nil
        case .scrollWheel:
            guard isOver?(p) == true, let e = NSEvent(cgEvent: event) else { return Unmanaged.passUnretained(event) }
            onScroll?(e)
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }
}

// MARK: - Liquid inside the Dock: a real wave simulation that the music vibrates and the icons splash

protocol SoundCloud: AnyObject {
    /// How far the view reaches outside the glass on every side.
    var outset: CGFloat { get }
    func hit(_ kind: BeatKind, strength: CGFloat)
    /// An icon landed back on its shadow: x is 0...1 across the glass.
    func splash(at x: CGFloat, strength: CGFloat)
    /// The mode starts (a wave rises from the bottom) or ends (a wave falls from the top).
    func sweep(up: Bool)
    /// A note played on the Dock (the number keys): a bright plume at x (0…1 across the glass).
    func note(at x: CGFloat, strength: CGFloat)
    /// Recording a loop: red rises through the liquid (and goes).
    func setRecording(_ on: Bool)
    /// Recording ends: committed (a loop was kept) or not (nothing was played).
    func setRecording(_ on: Bool, committed: Bool)
    /// A loop is playing: a low red light along the bottom.
    func setLooping(_ on: Bool)
    /// The loop came round to its start: its light brightens a moment.
    func loopCameRound()
    /// A note, its ink warm red when it is being recorded or comes from the loop.
    func note(at x: CGFloat, strength: CGFloat, red: Bool)
    /// A held piano key: the liquid keeps welling up at x while it is held (call every frame; strength 0…1).
    func sustain(at x: CGFloat, strength: CGFloat, dt: Double)
    /// Another piano sound: a short wave of its colour across the liquid.
    func colorWave(r: CGFloat, g: CGFloat, b: CGFloat)
    /// The colour of the loop being recorded (set before recording starts).
    func setLooperColor(r: CGFloat, g: CGFloat, b: CGFloat)
    /// A note in a loop's colour (recorded into it, or played by it).
    func note(at x: CGFloat, strength: CGFloat, r: CGFloat, g: CGFloat, b: CGFloat)
    /// presence: 0 hidden ... 1 full.
    func update(dt: Double, audio: AudioFrame, presence: CGFloat)
}

/// Shared smoothing of the audio values.
struct CloudState {
    var env: [CGFloat] = [0, 0, 0, 0]
    var flash: [CGFloat] = [0, 0, 0, 0]
    var level: CGFloat = 0
    var clock: Double = 0

    mutating func hit(_ kind: BeatKind, _ strength: CGFloat) {
        flash[kind.rawValue] = max(flash[kind.rawValue], strength)
    }

    mutating func advance(dt: Double, audio: AudioFrame) {
        clock += dt
        level += (audio.level - level) * CGFloat(1 - exp(-dt / 0.15))
        for b in 0..<4 {
            let target = b < audio.env.count ? audio.env[b] : 0
            let tau = target > env[b] ? 0.02 : 0.25
            env[b] += (target - env[b]) * CGFloat(1 - exp(-dt / tau))
            flash[b] *= CGFloat(exp(-dt / 0.15))
        }
    }
}

/// A real 2-D fluid (Jos Stam's "stable fluids") carrying coloured ink, on a small grid over the Dock.
/// It never stands still: a slowly changing, non-repeating swirl field (curl noise) keeps the ink moving
/// on its own, faster and stronger with the music. Beats and landings stir it; they don't draw on it.
/// Velocities are in cells per second; ink is RGB, about 0...1.
final class InkFluid {
    let nx = 160
    let ny = 14
    private var u: [Float], v: [Float], u0: [Float], v0: [Float]
    private var p: [Float], div: [Float], curl: [Float]
    private var r: [Float], g: [Float], b: [Float], r0: [Float], g0: [Float], b0: [Float]
    private var fu: [Float], fv: [Float]                 // forces gathered for the next step
    private(set) var rgba: [Float]                       // for the GPU: r, g, b, speed
    private var time: Float = 0
    var inkLife: Float = 3.0                             // seconds for ink to fade to a third
    var draining = false                                 // exit: the ink drains away quickly
    var buoyancy: Float = 26                             // ink rises by itself (cells/s² per unit of ink)

    init() {
        let n = 160 * 14
        let z = [Float](repeating: 0, count: n)
        u = z; v = z; u0 = z; v0 = z; p = z; div = z; curl = z
        r = z; g = z; b = z; r0 = z; g0 = z; b0 = z; fu = z; fv = z
        rgba = [Float](repeating: 0, count: n * 4)
    }

    // MARK: stirring (x, y are 0...1, y = 0 at the bottom)

    private func each(x: Float, y: Float, radius: Float, _ body: (Int, Float, Float, Float) -> Void) {
        let cx = x * Float(nx - 1), cy = y * Float(ny - 1)
        let i0 = max(0, Int(cx - 2.5 * radius)), i1 = min(nx - 1, Int(cx + 2.5 * radius))
        let j0 = max(0, Int(cy - 2.5 * radius)), j1 = min(ny - 1, Int(cy + 2.5 * radius))
        guard i0 <= i1, j0 <= j1 else { return }
        for j in j0...j1 {
            for i in i0...i1 {
                let dx = Float(i) - cx, dy = Float(j) - cy
                let w = exp(-(dx * dx + dy * dy) / (radius * radius))
                body(j * nx + i, w, dx, dy)
            }
        }
    }

    /// Push the fluid (velocity added directly, cells per second).
    func push(x: Float, y: Float, radius: Float, vx: Float, vy: Float) {
        each(x: x, y: y, radius: radius) { k, w, _, _ in u[k] += vx * w; v[k] += vy * w }
    }

    /// Outward burst (a landing, a splash).
    func burst(x: Float, y: Float, radius: Float, speed: Float) {
        each(x: x, y: y, radius: radius) { k, w, dx, dy in
            let d = max(0.5, sqrt(dx * dx + dy * dy))
            u[k] += speed * w * dx / d
            v[k] += speed * w * dy / d * 0.6
        }
    }

    /// A swirl (a snare).
    func swirl(x: Float, y: Float, radius: Float, speed: Float) {
        each(x: x, y: y, radius: radius) { k, w, dx, dy in
            let d = max(0.5, sqrt(dx * dx + dy * dy))
            u[k] += -speed * w * dy / d
            v[k] += speed * w * dx / d
        }
    }

    func ink(x: Float, y: Float, radius: Float, color: SIMD3<Float>, amount: Float) {
        each(x: x, y: y, radius: radius) { k, w, _, _ in
            let a = amount * w
            r[k] = min(1.6, r[k] + color.x * a); g[k] = min(1.6, g[k] + color.y * a); b[k] = min(1.6, b[k] + color.z * a)
        }
    }

    // MARK: simulation

    @inline(__always) private func idx(_ i: Int, _ j: Int) -> Int {
        min(ny - 1, max(0, j)) * nx + min(nx - 1, max(0, i))
    }

    @inline(__always) private func sample(_ f: [Float], _ x: Float, _ y: Float) -> Float {
        let xc = min(max(x, 0), Float(nx - 1) - 0.001), yc = min(max(y, 0), Float(ny - 1) - 0.001)
        let i0 = Int(xc), j0 = Int(yc)
        let fx = xc - Float(i0), fy = yc - Float(j0)
        let k = j0 * nx + i0
        let a = f[k], bb = f[k + 1], c = f[k + nx], d = f[k + nx + 1]
        return (a * (1 - fx) + bb * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
    }

    /// Value noise in 3-D (x, y, time) for the swirl field: smooth, never repeating.
    private func noise(_ x: Float, _ y: Float, _ z: Float) -> Float {
        func hash(_ i: Int32, _ j: Int32, _ k: Int32) -> Float {
            var h = UInt32(bitPattern: i &* 374761393 &+ j &* 668265263 &+ k &* 2147483647)
            h = (h ^ (h >> 13)) &* 1274126177
            return Float(h & 0xffff) / 65535
        }
        let xi = Int32(floor(x)), yi = Int32(floor(y)), zi = Int32(floor(z))
        let xf = x - floor(x), yf = y - floor(y), zf = z - floor(z)
        let sx = xf * xf * (3 - 2 * xf), sy = yf * yf * (3 - 2 * yf), sz = zf * zf * (3 - 2 * zf)
        func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }
        let c00 = lerp(hash(xi, yi, zi), hash(xi + 1, yi, zi), sx)
        let c10 = lerp(hash(xi, yi + 1, zi), hash(xi + 1, yi + 1, zi), sx)
        let c01 = lerp(hash(xi, yi, zi + 1), hash(xi + 1, yi, zi + 1), sx)
        let c11 = lerp(hash(xi, yi + 1, zi + 1), hash(xi + 1, yi + 1, zi + 1), sx)
        return lerp(lerp(c00, c10, sy), lerp(c01, c11, sy), sz)
    }

    /// energy: 0 (silence) ... 1 (loud). It speeds up and strengthens the fluid's own motion.
    func step(dt rawDt: Float, energy: Float) {
        let dt = min(rawDt, 1.0 / 30)
        time += dt
        let n = nx * ny

        // 1. Its own motion: curl of a drifting noise field (divergence-free swirls).
        let flowTime = time * (0.12 + 0.35 * energy)
        let strength: Float = 18 + 90 * energy
        for j in 0..<ny {
            for i in 0..<nx {
                let x = Float(i) * 0.055, y = Float(j) * 0.16
                let e: Float = 0.35
                let dpdy = noise(x, y + e, flowTime) - noise(x, y - e, flowTime)
                let dpdx = noise(x + e, y, flowTime) - noise(x - e, y, flowTime)
                let k = j * nx + i
                let inkHere = (r[k] + g[k] + b[k]) * 0.33
                u[k] += (dpdy * strength * 0.35 + fu[k]) * dt                 // little sideways drift
                v[k] += (-dpdx * strength * 0.5 + buoyancy * inkHere + fv[k]) * dt
                fu[k] = 0; fv[k] = 0
            }
        }

        // 2. Vorticity confinement: keeps small eddies alive (the "liquid" look).
        for j in 0..<ny {
            for i in 0..<nx {
                curl[j * nx + i] = 0.5 * ((v[idx(i + 1, j)] - v[idx(i - 1, j)]) - (u[idx(i, j + 1)] - u[idx(i, j - 1)]))
            }
        }
        let eps: Float = 1.5                  // below the friction, so eddies live on without running away
        for j in 1..<(ny - 1) {
            for i in 1..<(nx - 1) {
                let k = j * nx + i
                let gx = 0.5 * (abs(curl[k + 1]) - abs(curl[k - 1]))
                let gy = 0.5 * (abs(curl[k + nx]) - abs(curl[k - nx]))
                let len = max(1e-4, sqrt(gx * gx + gy * gy))
                u[k] += eps * (gy / len) * curl[k] * dt
                v[k] -= eps * (gx / len) * curl[k] * dt
            }
        }

        // 3. Move the velocity with itself, then make it incompressible.
        u0 = u; v0 = v
        for j in 0..<ny {
            for i in 0..<nx {
                let k = j * nx + i
                let x = Float(i) - dt * u0[k], y = Float(j) - dt * v0[k]
                u[k] = sample(u0, x, y)
                v[k] = sample(v0, x, y)
            }
        }
        project()

        // 4. Gentle friction, and walls: the tray's edges stop the flow going through them.
        let frictionX = exp(-dt * 1.8), frictionY = exp(-dt * 0.9)  // sideways motion settles sooner
        for k in 0..<n { u[k] *= frictionX; v[k] *= frictionY }
        for j in 0..<ny { u[j * nx] = 0; u[j * nx + nx - 1] = 0 }
        for i in 0..<nx { v[i] = 0; v[(ny - 1) * nx + i] = 0 }

        // 5. Carry the ink, and let it fade.
        r0 = r; g0 = g; b0 = b
        let life = draining ? Float(0.35) : inkLife
        let fade = exp(-dt / life)
        for j in 0..<ny {
            for i in 0..<nx {
                let k = j * nx + i
                let x = Float(i) - dt * u[k], y = Float(j) - dt * v[k]
                r[k] = sample(r0, x, y) * fade
                g[k] = sample(g0, x, y) * fade
                b[k] = sample(b0, x, y) * fade
            }
        }

        for k in 0..<n {
            rgba[k * 4] = r[k]; rgba[k * 4 + 1] = g[k]; rgba[k * 4 + 2] = b[k]
            rgba[k * 4 + 3] = sqrt(u[k] * u[k] + v[k] * v[k])
        }
    }

    private func project() {
        for j in 0..<ny {
            for i in 0..<nx {
                let k = j * nx + i
                div[k] = 0.5 * ((u[idx(i + 1, j)] - u[idx(i - 1, j)]) + (v[idx(i, j + 1)] - v[idx(i, j - 1)]))
                p[k] = 0
            }
        }
        for _ in 0..<20 {                     // Gauss-Seidel
            for j in 0..<ny {
                for i in 0..<nx {
                    p[j * nx + i] = (p[idx(i - 1, j)] + p[idx(i + 1, j)] + p[idx(i, j - 1)] + p[idx(i, j + 1)] - div[j * nx + i]) * 0.25
                }
            }
        }
        for j in 0..<ny {
            for i in 0..<nx {
                let k = j * nx + i
                u[k] -= 0.5 * (p[idx(i + 1, j)] - p[idx(i - 1, j)])
                v[k] -= 0.5 * (p[idx(i, j + 1)] - p[idx(i, j - 1)])
            }
        }
    }
}

let fluidShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; float2 uv; };

struct U {
    float4 size;   // drawable w, h (px), outset (px), corner radius (px)
    float4 time;   // clock, presence, level, backing scale
    float4 sweep;  // start band: progress (0...1, < 0 = none), kick pulse, unused, unused
    float4 fill;   // exit curtain: progress (0...1, < 0 = none); the playing loops' colour
    float4 tint;   // looper: recording glow, loop playing, the loop's beat, unused
    float4 wave;   // a wave of colour (another piano sound, or recording): progress (< 0 = none), colour
    float4 wave1;  // (up to three at once: a new one never cuts the one before)
    float4 wave2;
    float4 looper; // recording abandoned: progress of the glow slipping away (< 0 = none); the recording loop's colour
};

vertex VOut fluid_vertex(uint vid [[vertex_id]]) {
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = p;
    return o;
}

static float sdRound(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

static float4 F(texture2d<float, access::read> t, float2 g) {
    uint w = t.get_width();
    uint h = t.get_height();
    float2 p = clamp(g, 0.0, 1.0) * float2(float(w - 1), float(h - 1));
    uint2 i0 = uint2(floor(p));
    uint2 i1 = min(i0 + uint2(1, 1), uint2(w - 1, h - 1));
    float2 f = p - floor(p);
    float4 a = t.read(i0);
    float4 b = t.read(uint2(i1.x, i0.y));
    float4 c = t.read(uint2(i0.x, i1.y));
    float4 d = t.read(i1);
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

static float luma(float3 c) { return max(c.r, max(c.g, c.b)); }
static float3 tone(float3 ink) { return 1.0 - exp(-ink * 1.7); }

fragment float4 fluid_fragment(VOut in [[stage_in]], constant U& u [[buffer(0)]],
                               texture2d<float, access::read> ink [[texture(0)]]) {
    float s = u.time.w;
    float2 px = in.uv * u.size.xy;
    float2 c = u.size.xy * 0.5;
    float2 hb = max(c - float2(u.size.z), float2(1.0));
    float d = sdRound(px - c, hb, min(u.size.w, hb.y));
    float inside = 1.0 - smoothstep(-1.0 * s, 0.5 * s, d);
    if (inside <= 0.0) { return float4(0.0); }
    float2 g = (px - (c - hb)) / (2.0 * hb);
    float t = u.time.x;

    float2 bent = g;

    // The ink (1.1's look).
    float4 q = F(ink, bent);
    float3 col = tone(q.rgb);

    // A soft glow around dense ink: the liquid seems lit from inside.
    float ex = 1.0 / float(ink.get_width() - 1);
    float ey = 1.0 / float(ink.get_height() - 1);
    float3 glow = (tone(F(ink, bent + float2(4.0 * ex, 0.0)).rgb) + tone(F(ink, bent - float2(4.0 * ex, 0.0)).rgb)
                 + tone(F(ink, bent + float2(0.0, 2.0 * ey)).rgb) + tone(F(ink, bent - float2(0.0, 2.0 * ey)).rgb)) * 0.25;

    // Light on the ink surface.
    float gx = luma(tone(F(ink, bent + float2(ex, 0.0)).rgb)) - luma(tone(F(ink, bent - float2(ex, 0.0)).rgb));
    float gy = luma(tone(F(ink, bent + float2(0.0, ey)).rgb)) - luma(tone(F(ink, bent - float2(0.0, ey)).rgb));
    float3 n = normalize(float3(-gx * 4.0, -gy * 1.6, 1.0));
    float3 L = normalize(float3(-0.35, 0.65, 0.68));
    float glint = pow(max(0.0, dot(reflect(-L, n), float3(0.0, 0.0, 1.0))), 26.0) * (0.35 + luma(col));
    float streak = clamp((q.a - 6.0) * 0.015, 0.0, 0.25) * luma(col);

    float3 rgb = col * 0.85 + glow * 0.22 + float3(1.0) * (glint * 0.32 + streak);
    float rest = 0.025 + 0.04 * u.time.z;
    rgb += float3(0.55, 0.62, 1.0) * rest;
    rgb *= 1.0 + 0.12 * u.sweep.y;                        // a gentle pulse on each kick

    // Light catching the liquid along the top inside edge of the glass, and a little depth at the bottom.
    float edgeTop = exp(-(1.0 - g.y) / 0.08) * 0.10;
    rgb += float3(1.0) * edgeTop * (0.3 + luma(col));
    rgb *= 1.0 - 0.18 * exp(-g.y / 0.15);

    // Start: a bright band of light sweeping up through the liquid.
    if (u.sweep.x >= 0.0) {
        float front = mix(-0.3, 1.3, u.sweep.x);
        float k = (g.y - front) / 0.18;
        rgb += float3(0.95, 0.9, 1.0) * exp(-k * k) * sin(3.14159 * clamp(u.sweep.x, 0.0, 1.0)) * 0.8;
    }

    // The looper, as light rather than paint. Recording: a soft red glow gathers in from the Dock's edges
    // and breathes there, like a recording light seen through glass; the liquid itself stays as it is.
    // A loop playing: a low red light along the bottom edge, quiet, that brightens each time the loop
    // comes round (its beat), then settles.
    float edgeDist = -d / (2.0 * hb.y);                     // from the glass's edge inward, in Dock heights
    float slip = u.looper.x;                                 // nothing recorded: the red slips away
    float recAmt = u.tint.x;
    if (slip >= 0.0) {
        // back out through the edges: the glow draws itself thin against the glass, a last brighter line,
        // and it is gone
        recAmt *= 1.0 - smoothstep(0.35, 1.0, slip);
    }
    if (recAmt > 0.001) {
        float reach = (0.05 + 0.17 * recAmt) * (slip >= 0.0 ? max(0.12, 1.0 - slip) : 1.0);
        float halo = exp(-max(edgeDist, 0.0) / reach);
        float breathe = slip >= 0.0 ? 1.0 + 0.6 * sin(3.14159 * min(1.0, slip * 1.6))
                                    : 0.62 + 0.38 * (0.5 + 0.5 * sin(t * 4.2));
        float3 recC = u.looper.yzw;                                             // this loop's colour
        rgb = mix(rgb, rgb * (float3(0.84) + 0.24 * recC), 0.35 * recAmt);      // a little of its warmth
        rgb += recC * halo * breathe * 0.75 * recAmt;
    }
    if (u.tint.y > 0.001) {
        float low = exp(-max(g.y, 0.0) / (0.10 + 0.08 * u.tint.z));
        float lift = 0.32 + 0.68 * u.tint.z;
        rgb += u.fill.yzw * low * lift * 0.7 * u.tint.y;
    }

    // Waves of colour (another piano sound): the colour washes up through the liquid from the bottom, a
    // soft light at its front (in the manner of the start), lingers a moment and fades. Each new one is
    // laid over the last, so quick changes still read clearly, the newest on top.
    float4 waves[3] = { u.wave, u.wave1, u.wave2 };
    for (int i = 0; i < 3; i++) {
        float4 w = waves[i];
        if (w.x < 0.0) { continue; }
        float rise = 1.0 - pow(1.0 - clamp(w.x / 0.55, 0.0, 1.0), 2.0);   // fast up, easing
        float front = mix(-0.25, 1.45, rise);
        float washed = smoothstep(front, front - 0.38, g.y);                // under the front: coloured
        float fade = 1.0 - smoothstep(0.5, 1.0, w.x);
        float3 tinted = w.yzw * (0.4 + 0.75 * luma(rgb));
        rgb = mix(rgb, tinted, clamp(washed * fade * 0.82, 0.0, 1.0));
        float k = (g.y - front + 0.06) / 0.16;
        rgb += w.yzw * exp(-k * k) * (1.0 - smoothstep(0.3, 0.7, w.x)) * 0.35;   // the light at its front
    }

    // End: a soft curtain of light sweeps down through the Dock (the reverse of the start). Above it the
    // liquid has dissolved into light and is gone; at the curtain its colours brighten as they dissolve.
    float keep = 1.0;
    if (u.fill.x >= 0.0) {
        float ep = clamp(u.fill.x, 0.0, 1.0);
        float e = ep * ep * (3.0 - 2.0 * ep);
        // An organic edge: it ripples and lags where the liquid is rich (the colour clings a moment longer).
        float wobble = 0.10 * sin(g.x * 6.3 + t * 2.3) + 0.05 * sin(g.x * 15.1 - t * 4.1) + 0.03 * sin(g.x * 31.0 + t * 7.0);
        float cling = 0.14 * (luma(col) - 0.3);
        float front = mix(1.35, -0.4, e) + wobble * sin(3.14159 * ep) + cling;
        float k = (g.y - front) / 0.17;
        float band = exp(-k * k) * sin(3.14159 * ep);
        keep = smoothstep(front + 0.16, front - 0.04, g.y);
        float halo = exp(-max(0.0, g.y - front) / 0.22) * (1.0 - keep) * (1.0 - e);
        rgb = mix(rgb * keep, float3(1.0, 0.95, 1.0), clamp(band * 0.55, 0.0, 1.0)) + col * halo * 0.35;
        rgb += float3(0.95, 0.9, 1.0) * band * 0.45;
    }

    float alpha = clamp(luma(rgb), 0.0, 0.8);
    rgb = min(rgb, float3(alpha));
    return float4(rgb, alpha) * inside * u.time.y;
}
"""

struct FluidUniforms {
    var size = SIMD4<Float>(repeating: 0)
    var time = SIMD4<Float>(repeating: 0)
    var sweep = SIMD4<Float>(repeating: 0)
    var fill = SIMD4<Float>(repeating: 0)
    var tint = SIMD4<Float>(repeating: 0)
    var wave = SIMD4<Float>(-1, 0, 0, 0)
    var wave1 = SIMD4<Float>(-1, 0, 0, 0)
    var wave2 = SIMD4<Float>(-1, 0, 0, 0)
    var looper = SIMD4<Float>(-1, 0, 0, 0)
}

final class FluidView: NSView, SoundCloud {
    let outset: CGFloat = 2
    private let commands: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let texture: MTLTexture
    private var exitStart: Double = -1                  // the end: the curtain of light
    static let exitSeconds: Double = 0.9                // the icons are drawn down by the same curtain
    /// Plumes: the music releases colour from the bottom of the Dock at free, random places; it rises by
    /// itself (buoyancy), curls and spreads, and fades. Low, mid and high parts of the spectrum each build up
    /// a "budget" (more when they are playing, much more when they rise) that is spent on plumes.
    private var budget: [Float] = [0, 0, 0]
    private var lastPlumeX: Float = 0.5

    /// Eddies: the richness of 1.5's currents without the running from side to side. Each one circles
    /// around its own spot (which itself drifts very slowly), stirring the liquid locally and carrying one
    /// part of the music (low, mid, high) into it. The music speeds up their turning, not their travel.
    private struct Eddy {
        var home: Float          // centre, 0...1 along the Dock
        var angle: Float
        let spin: Float          // +1 / -1
        let reach: Float         // how far it swings sideways (fraction of the Dock)
        let group: Int
        let size: Float          // radius, in cells
        var pulse: Float = 0     // a beat makes it swell for a moment
    }
    private var eddies: [Eddy] = [
        Eddy(home: 0.14, angle: 0.0, spin: 1, reach: 0.045, group: 0, size: 4.2),
        Eddy(home: 0.38, angle: 2.1, spin: -1, reach: 0.040, group: 1, size: 3.2),
        Eddy(home: 0.55, angle: 4.0, spin: 1, reach: 0.050, group: 0, size: 4.0),
        Eddy(home: 0.74, angle: 1.0, spin: -1, reach: 0.040, group: 1, size: 3.0),
        Eddy(home: 0.90, angle: 3.3, spin: 1, reach: 0.035, group: 2, size: 2.4)
    ]

    private func turnEddies(dt: Float, groups: [Float], rises: [Float], energy: Float) {
        for i in 0..<eddies.count {
            var e = eddies[i]
            let value = groups[e.group], rise = rises[e.group]
            e.angle += dt * e.spin * (0.5 + 2.2 * energy + 3 * rise)
            e.home += dt * 0.006 * sin(e.angle * 0.13 + Float(i))            // very slow drift
            e.home = min(0.93, max(0.07, e.home))
            e.pulse = max(0, e.pulse - dt * 2.5)
            let x = e.home + e.reach * cos(e.angle)
            let y = 0.5 + 0.28 * sin(e.angle * 1.3)
            // stir along the circle (tangent), so the liquid turns in place instead of travelling
            let tx = -sin(e.angle) * e.spin, ty = cos(e.angle * 1.3) * 1.3 * e.spin
            let stir = 10 + 40 * value + 30 * e.pulse
            fluid.push(x: x, y: y, radius: e.size * (1 + 0.4 * e.pulse), vx: tx * stir * 0.5, vy: ty * stir)
            fluid.ink(x: x, y: y, radius: e.size * 0.8, color: color(x + 0.12 * Float(e.group)),
                      amount: dt * (0.12 + 0.85 * value) + 0.10 * rise)
            eddies[i] = e
        }
    }

    /// A beat swells the nearest eddy of its kind (low for kick/bass, mid for snare, high for hats).
    private func swell(group: Int, strength: Float) {
        guard let i = eddies.indices.filter({ eddies[$0].group == group }).randomElement() else { return }
        eddies[i].pulse = min(1, eddies[i].pulse + strength)
        fluid.burst(x: eddies[i].home, y: 0.5, radius: eddies[i].size * 1.4, speed: 18 * strength)
    }

    private let metal = CAMetalLayer()
    private let scale: CGFloat
    private let fluid = InkFluid()
    private var state = CloudState()
    private var sweepStart: Double = -1
    private var sweepUp = true
    private var surgeUntil: Double = -1                 // the start: ink keeps welling up from below
    private var hue: Float = 0
    private var emitters: [Float] = [0.2, 0.5, 0.8]     // slow sources of colour near the bottom (x, 0...1)
    private var specSlow = [Float](repeating: 0, count: AudioFrame.specCount)
    private var brightness: Float = 0                   // the song's timbre: 0 = dark/bassy, 1 = bright
    private var rng = SystemRandomNumberGenerator()

    private static let palette: [SIMD3<Float>] = [
        SIMD3(0.33, 0.56, 1.00), SIMD3(0.64, 0.46, 1.00), SIMD3(1.00, 0.48, 0.72),
        SIMD3(1.00, 0.68, 0.42), SIMD3(0.40, 0.84, 1.00)
    ]

    /// A colour from the palette, drifting over time and along the Dock.
    private func color(_ x: Float) -> SIMD3<Float> {
        let h = (x * 0.8 + hue + 0.25 * brightness).truncatingRemainder(dividingBy: 1) * Float(FluidView.palette.count)
        let i = Int(h) % FluidView.palette.count, j = (i + 1) % FluidView.palette.count
        let t = h - floor(h)
        return FluidView.palette[i] * (1 - t) + FluidView.palette[j] * t
    }

    /// The GPU program is compiled once (at launch, see prepare()), so the first start does not wait for it.
    private static var shared: (device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState)?

    @discardableResult
    static func prepare() -> (device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState)? {
        if let s = shared { return s }
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }
        let library: MTLLibrary
        do { library = try d.makeLibrary(source: fluidShaderSource, options: nil) } catch {
            NSLog("Docktave: fluid shader failed: \(error)")
            return nil
        }
        guard let vf = library.makeFunction(name: "fluid_vertex"),
              let ff = library.makeFunction(name: "fluid_fragment") else { return nil }
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = vf
        pd.fragmentFunction = ff
        pd.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let p = try? d.makeRenderPipelineState(descriptor: pd) else { return nil }
        shared = (device: d, queue: q, pipeline: p)
        return shared
    }

    init?(frame: NSRect, scale: CGFloat) {
        guard let gpu = FluidView.prepare() else { return nil }
        let d = gpu.device, q = gpu.queue, p = gpu.pipeline
        func makeTexture(_ format: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture? {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = d.hasUnifiedMemory ? .shared : .managed
            return d.makeTexture(descriptor: td)
        }
        guard let tex = makeTexture(.rgba32Float, fluid.nx, fluid.ny) else { return nil }
        commands = q
        pipeline = p
        texture = tex
        self.scale = scale
        super.init(frame: frame)
        wantsLayer = true
        metal.device = d
        metal.pixelFormat = .bgra8Unorm
        metal.isOpaque = false
        metal.framebufferOnly = true
        metal.contentsScale = scale
        metal.isHidden = true
        layer?.addSublayer(metal)
        fitDrawable()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func fitDrawable() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.frame = bounds
        metal.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        CATransaction.commit()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { fitDrawable() }
    }

    private func random(_ lo: Float, _ hi: Float) -> Float { Float.random(in: lo...hi, using: &rng) }

    func hit(_ kind: BeatKind, strength: CGFloat) {
        state.hit(kind, strength)
        let s = Float(strength)
        switch kind {
        case .kick:     // a strong plume wells up somewhere, and a low eddy swells
            plume(group: 0, strength: 0.6 + 0.4 * s)
            swell(group: 0, strength: s)
        case .bass:     // the body of the liquid lifts gently
            fluid.burst(x: random(0.2, 0.8), y: 0.2, radius: 9, speed: 10 * s)
        case .snare:    // a mid eddy swells
            swell(group: 1, strength: s)
        case .hat:      // the high eddy flickers; strong hats send a small plume
            swell(group: 2, strength: 0.5 * s)
            if s > 0.5 { plume(group: 2, strength: 0.5 * s) }
        }
    }

    /// A new plume somewhere along the Dock, not too close to the previous one.
    private func plume(group: Int, strength: Float) {
        var x = random(0.05, 0.95)
        if abs(x - lastPlumeX) < 0.12 { x = (x + 0.5).truncatingRemainder(dividingBy: 0.9) + 0.05 }
        lastPlumeX = x
        let radii: [Float] = [3.4, 2.6, 1.9], lift: [Float] = [1.0, 1.2, 1.4], richness: [Float] = [1.0, 0.8, 0.6]
        let radius = radii[group]
        fluid.push(x: x, y: 0.04, radius: radius, vx: random(-3, 3), vy: (14 + 30 * strength) * lift[group])
        fluid.ink(x: x, y: 0.08, radius: radius * 0.9, color: color(x + 0.12 * Float(group)),
                  amount: (0.16 + 0.34 * strength) * richness[group])
    }

    /// Landings no longer touch the liquid: it shows only the music.
    func splash(at x: CGFloat, strength: CGFloat) {}

    // the looper's light: recording glow, loop glow, and the loop's beat
    private var recGlow: Float = 0, loopGlow: Float = 0, loopBeat: Float = 0
    private var isRecording = false, isLooping = false
    private var waves: [(start: Double, color: SIMD3<Float>)] = []
    static let waveSeconds = 1.4
    func setRecording(_ on: Bool) { setRecording(on, committed: false) }
    /// Recording ends: committed (a loop was kept) the red pours down from the top into the loop's light;
    /// not (nothing was played) it slips back out through the edges.
    /// The two endings are played in the liquid itself (pushes, swirls, ink), like the start and the end.
    ///  - Kept: red ink gathers along the top and falls through the liquid, heavy, curling as it goes; it
    ///    lands on the bottom and splashes out sideways, and there the loop's light flares and stays.
    ///  - Nothing recorded: the liquid gives a short shake, side to side and settling (a "no"), and the red
    ///    shaken loose thins out and is gone.
    func setRecording(_ on: Bool, committed: Bool) {
        if !on && isRecording {
            if committed { loopColor = looperRed; pour() } else { slipStart = state.clock; slipFrom = recGlow; shake() }
        }
        isRecording = on
        if on { slipStart = -1 }
    }

    private var scheduled: [(at: Double, run: () -> Void)] = []
    private func later(_ dt: Double, _ run: @escaping () -> Void) { scheduled.append((state.clock + dt, run)) }
    /// The colour of the loop being recorded (each of the ten loops has its own; the first is red), and of
    /// the low light of the loops playing (the last one kept).
    private var looperRed = SIMD3<Float>(1.0, 0.2, 0.16)
    private var loopColor = SIMD3<Float>(1.0, 0.22, 0.17)
    func setLooperColor(r: CGFloat, g: CGFloat, b: CGFloat) { looperRed = SIMD3<Float>(Float(r), Float(g), Float(b)) }
    func note(at x: CGFloat, strength: CGFloat, r: CGFloat, g: CGFloat, b: CGFloat) {
        let fx = Float(min(0.98, max(0.02, x))), s = Float(strength)
        fluid.push(x: fx, y: 0.03, radius: 2.8, vx: random(-4, 4), vy: 36 + 40 * s)
        fluid.swirl(x: fx, y: 0.35, radius: 2.4, speed: (random(0, 1) < 0.5 ? -1 : 1) * 18 * s)
        fluid.ink(x: fx, y: 0.08, radius: 2.6, color: SIMD3<Float>(Float(r), Float(g), Float(b)), amount: 0.32 + 0.4 * s)
    }

    private func pour() {
        pourStart = state.clock
        landed = false
        let n = 9
        for i in 0..<n {                                           // gathered along the top…
            let x = (Float(i) + random(0.2, 0.8)) / Float(n)
            fluid.ink(x: x, y: random(0.82, 0.95), radius: 2.6, color: looperRed, amount: 0.55)
            fluid.push(x: x, y: 0.9, radius: 3.0, vx: random(-6, 6), vy: -random(80, 110))
        }
        for step in 1...3 {                                        // …falling, heavy, curling
            later(0.08 * Double(step)) { [weak self] in
                guard let self = self else { return }
                for _ in 0..<5 {
                    let x = self.random(0.05, 0.95)
                    self.fluid.push(x: x, y: 0.75 - 0.15 * Float(step), radius: 3.2, vx: self.random(-10, 10), vy: -self.random(70, 100))
                    self.fluid.swirl(x: x, y: 0.5, radius: 2.6, speed: (self.random(0, 1) < 0.5 ? -1 : 1) * self.random(12, 24))
                }
            }
        }
        later(0.36) { [weak self] in                               // …and lands: a splash out to the sides
            guard let self = self else { return }
            for i in 0..<10 {
                let x = (Float(i) + 0.5) / 10
                let out: Float = x < 0.5 ? -1 : 1
                self.fluid.push(x: x, y: 0.06, radius: 2.8, vx: out * self.random(45, 75), vy: self.random(15, 35))
                self.fluid.ink(x: x, y: 0.05, radius: 2.2, color: self.looperRed, amount: 0.3)
            }
            self.loopBeat = 1
            self.landed = true
        }
    }

    private func shake() {
        let kicks: [(Double, Float)] = [(0.0, 75), (0.12, -85), (0.24, 55), (0.36, -28)]
        for (when, vx) in kicks {
            later(when) { [weak self] in
                guard let self = self else { return }
                for i in 0..<10 {
                    let x = (Float(i) + 0.5) / 10
                    self.fluid.push(x: x, y: self.random(0.25, 0.75), radius: 3.6, vx: vx * self.random(0.8, 1.1), vy: self.random(-6, 6))
                }
            }
        }
        for x: Float in [0.04, 0.96, 0.3, 0.7] {                  // the red shaken loose from the edges
            fluid.ink(x: x, y: random(0.3, 0.8), radius: 2.0, color: looperRed, amount: 0.25)
        }
    }
    func setLooping(_ on: Bool) {
        isLooping = on
    }
    func loopCameRound() { loopBeat = 1 }
    private var pourStart: Double = -1, slipStart: Double = -1, slipFrom: Float = 0
    private var landed = false
    func colorWave(r: CGFloat, g: CGFloat, b: CGFloat) { addWave(SIMD3<Float>(Float(r), Float(g), Float(b))) }
    private func addWave(_ c: SIMD3<Float>) {
        waves.append((state.clock, c))
        if waves.count > 3 { waves.removeFirst() }                    // (the oldest is nearly done by then)
    }
    func sustain(at x: CGFloat, strength: CGFloat, dt: Double) {
        let fx = Float(min(0.97, max(0.03, x))), s = Float(strength), d = Float(dt)
        fluid.push(x: fx + random(-0.02, 0.02), y: 0.04, radius: 2.2, vx: random(-3, 3), vy: (20 + 34 * s))
        fluid.ink(x: fx, y: 0.06, radius: 2.0, color: color(fx + 0.3), amount: d * (0.9 + 1.6 * s))
    }

    func note(at x: CGFloat, strength: CGFloat) { note(at: x, strength: strength, red: false) }
    /// red: a note going into the loop (recording) or coming from it: its ink is warm red.
    func note(at x: CGFloat, strength: CGFloat, red: Bool) {
        let fx = Float(min(0.98, max(0.02, x))), s = Float(strength)
        let c = red ? SIMD3<Float>(1.0, 0.22, 0.18) : color(fx + 0.3)
        fluid.push(x: fx, y: 0.03, radius: 2.8, vx: random(-4, 4), vy: 36 + 40 * s)
        fluid.swirl(x: fx, y: 0.35, radius: 2.4, speed: (random(0, 1) < 0.5 ? -1 : 1) * 18 * s)
        fluid.ink(x: fx, y: 0.08, radius: 2.6, color: c, amount: 0.32 + 0.4 * s)
    }

    func sweep(up: Bool) {
        if up {
            // The start: a surge of colour rises from the bottom and fills the Dock.
            sweepStart = state.clock
            surgeUntil = state.clock + 0.45
            exitStart = -1
            fluid.draining = false
        } else {
            // The end: a curtain of light sweeps down; the colour is gently drawn down ahead of it.
            sweepStart = -1
            exitStart = state.clock
            // Not one straight push: uneven, curling pulls downward, so the colour leaves organically.
            for _ in 0..<7 {
                let x = random(0.05, 0.95)
                fluid.push(x: x, y: random(0.6, 0.95), radius: random(2.5, 4.5), vx: random(-8, 8), vy: -random(25, 60))
                fluid.swirl(x: x, y: random(0.35, 0.7), radius: 3, speed: (random(0, 1) < 0.5 ? -1 : 1) * random(15, 30))
            }
        }
    }

    func update(dt: Double, audio: AudioFrame, presence: CGFloat) {
        state.advance(dt: dt, audio: audio)
        hue = (hue + Float(dt) * (0.01 + 0.03 * Float(state.level))).truncatingRemainder(dividingBy: 1)

        // Each wave of colour surges up in the ink for its first moments, like the start does.
        for w in waves where state.clock - w.start < 0.5 {
            for i in 0..<6 {
                let x = (Float(i) + random(0.1, 0.9)) / 6
                fluid.push(x: x, y: 0.0, radius: 2.4, vx: random(-8, 8), vy: 85)
                fluid.ink(x: x, y: 0.05, radius: 2.2, color: w.color, amount: 0.4)
            }
        }
        if state.clock < surgeUntil {
            for i in 0..<10 {
                let x = (Float(i) + random(0.1, 0.9)) / 10
                fluid.push(x: x, y: 0.0, radius: 2.4, vx: random(-10, 10), vy: 120)
                fluid.ink(x: x, y: 0.05, radius: 2.2, color: color(x), amount: 0.5)
            }
        }

        // The music, split in low / mid / high parts of the spectrum, each relative to its
        // own recent peak (so it works at any volume); a rising part pushes harder.
        let spec = audio.spec.map { Float($0) }
        var groups: [Float] = [0, 0, 0], rises: [Float] = [0, 0, 0]
        if spec.count == AudioFrame.specCount {
            var weighted: Float = 0, total: Float = 0
            let ranges = [0..<7, 7..<15, 15..<24]
            for b in 0..<spec.count {
                weighted += Float(b) * spec[b]; total += spec[b]
                specSlow[b] += (spec[b] - specSlow[b]) * min(1, Float(dt) / 0.35)
            }
            for (gi, r) in ranges.enumerated() {
                var v: Float = 0, sl: Float = 0
                for b in r { v += spec[b]; sl += specSlow[b] }
                groups[gi] = v / Float(r.count)
                rises[gi] = max(0, (v - sl) / Float(r.count))
            }
            if total > 0.05 {
                brightness += (weighted / total / Float(spec.count - 1) - brightness) * min(1, Float(dt) / 2.5)
            }
        }
        // Spend the music on plumes.
        let low: CGFloat = max(state.env[0], state.env[1])
        let mix: CGFloat = state.level * 1.2 + low * 0.4
        let energy = Float(min(1, mix))
        if exitStart < 0 {
            turnEddies(dt: Float(dt), groups: groups, rises: rises, energy: energy)
            for gi in 0..<3 {
                let share: [Float] = [0.5, 0.4, 0.3]          // fewer plumes: the eddies carry most of it
                budget[gi] += Float(dt) * (0.15 + 1.6 * groups[gi] + 9 * rises[gi]) * share[gi]
                if budget[gi] >= 1 {
                    budget[gi] -= 1
                    plume(group: gi, strength: min(1, groups[gi] + 2 * rises[gi]))
                }
            }
        }

        // Ambient colour: a few slow sources drift along the Dock; the music makes them richer.
        for e in 0..<emitters.count {
            emitters[e] = min(0.95, max(0.05, emitters[e] + random(-0.002, 0.002)))
            fluid.ink(x: emitters[e], y: random(0.1, 0.3), radius: 2.4, color: color(emitters[e]),
                      amount: Float(dt) * (0.12 + 0.5 * energy))
        }
        fluid.step(dt: Float(dt), energy: energy)


        metal.isHidden = presence <= 0.001
        guard !metal.isHidden else { return }

        fluid.rgba.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, fluid.nx, fluid.ny), mipmapLevel: 0,
                                withBytes: base, bytesPerRow: fluid.nx * 4 * MemoryLayout<Float>.size)
            }
        }

        var u = FluidUniforms()
        let s = Float(scale)
        u.size = SIMD4<Float>(Float(bounds.width) * s, Float(bounds.height) * s, Float(outset) * s, Float(Geometry.glassRadius) * s)
        u.time = SIMD4<Float>(Float(state.clock), Float(presence), Float(state.level), s)
        var progress: Float = -1
        if sweepStart >= 0 {
            progress = Float((state.clock - sweepStart) / 0.8)
            if progress > 1 { sweepStart = -1; progress = -1 }
        }
        u.sweep = SIMD4<Float>(progress, Float(state.flash[0]), 0, 0)
        let exitProgress: Float = exitStart >= 0 ? Float((state.clock - exitStart) / FluidView.exitSeconds) : -1
        u.fill = SIMD4<Float>(exitProgress, loopColor.x, loopColor.y, loopColor.z)
        // eased like the rest of the liquid: in a little quicker than out
        recGlow += ((isRecording ? 1 : 0) - recGlow) * min(1, Float(dt) / (isRecording ? 0.35 : 0.5))
        // (while the red is still pouring down, the loop's light waits for it to land)
        let loopWant: Float = isLooping && (pourStart < 0 || landed) ? 1 : 0
        loopGlow += (loopWant - loopGlow) * min(1, Float(dt) / 0.35)
        loopBeat *= exp(-Float(dt) / 0.45)
        let due = scheduled.filter { $0.at <= state.clock }
        scheduled.removeAll { $0.at <= state.clock }
        for e in due { e.run() }
        if pourStart >= 0 && state.clock - pourStart > 1.0 { pourStart = -1 }
        var slip: Float = -1
        if slipStart >= 0 {
            slip = Float((state.clock - slipStart) / 0.5)
            if slip > 1 { slipStart = -1; slip = -1 }
        }
        u.tint = SIMD4<Float>(slip >= 0 ? slipFrom : recGlow, loopGlow, loopBeat, -1)
        u.looper = SIMD4<Float>(slip, looperRed.x, looperRed.y, looperRed.z)
        waves.removeAll { state.clock - $0.start > FluidView.waveSeconds }
        var slots = [SIMD4<Float>](repeating: SIMD4<Float>(-1, 0, 0, 0), count: 3)
        for (i, w) in waves.prefix(3).enumerated() {
            slots[i] = SIMD4<Float>(Float((state.clock - w.start) / FluidView.waveSeconds), w.color.x, w.color.y, w.color.z)
        }
        u.wave = slots[0]; u.wave1 = slots[1]; u.wave2 = slots[2]

        guard let drawable = metal.nextDrawable(), let cb = commands.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<FluidUniforms>.stride, index: 0)
        enc.setFragmentTexture(texture, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }
}

/// Fallback without Metal: nothing inside the glass (better calm than wrong).
final class QuietCloud: NSView, SoundCloud {
    let outset: CGFloat = 0
    func hit(_ kind: BeatKind, strength: CGFloat) {}
    func splash(at x: CGFloat, strength: CGFloat) {}
    func sweep(up: Bool) {}
    func note(at x: CGFloat, strength: CGFloat) {}
    func setRecording(_ on: Bool) {}
    func setRecording(_ on: Bool, committed: Bool) {}
    func setLooping(_ on: Bool) {}
    func loopCameRound() {}
    func note(at x: CGFloat, strength: CGFloat, red: Bool) {}
    func sustain(at x: CGFloat, strength: CGFloat, dt: Double) {}
    func colorWave(r: CGFloat, g: CGFloat, b: CGFloat) {}
    func setLooperColor(r: CGFloat, g: CGFloat, b: CGFloat) {}
    func note(at x: CGFloat, strength: CGFloat, r: CGFloat, g: CGFloat, b: CGFloat) {}
    func update(dt: Double, audio: AudioFrame, presence: CGFloat) {}
}




// MARK: - Replica items (live: re-read from the real Dock while dancing)

final class DockTile {
    let key: String
    let subrole: String
    var element: AXUIElement
    var title: String
    var running: Bool
    var badge: String?
    var icon: NSImage?

    // layout (Cocoa coordinates, window = main screen)
    var x: CGFloat              // left edge of the cell, as drawn (glides toward targetX)
    var targetX: CGFloat
    var width: CGFloat
    var appear: CGFloat = 0     // 0 = not there yet / gone, 1 = fully in the Dock
    var leaving = false
    var pressed = false
    var glow: CGFloat = 0       // 0...1, fades in while the pointer is on its place in the Dock
    var flash: CGFloat = 0      // 0...1: lit a moment in a loop's colour, when a note of that loop plays it
    var flashColor: (CGFloat, CGFloat, CGFloat) = (1, 0.2, 0.16)
    var hops: [Double] = []     // (unused since 1.4)
    var hopHeight: CGFloat = 0
    var exitFrom: CGFloat = 0
    var ejectAt: Double?        // the start: held at rest until the rising wave ejects it

    // physics
    var y: CGFloat = 0
    var vy: CGFloat = 0
    var rest: Double            // time left on the Dock before it may launch again
    let seed: Int
    var landings = 0
    let gain: CGFloat           // same music for everyone, slightly different strength (0.91 ... 1.09)
    let taste: [CGFloat]        // personal leaning per instrument (kick, bass, snare, hat), around 1
    let weight: CGFloat         // personal gravity multiplier, around 1
    var ceiling: CGFloat
    lazy var shadow: NSImage? = icon.flatMap { makeShadow(from: $0) }
    var squash: CGFloat = 0     // + wider and shorter, - taller and narrower
    var squashV: CGFloat = 0
    var hold: CGFloat = 0       // 1 while its piano key is held: it floats up and hovers (a sustained note)
    var holdSince: Double = 0
    var holdBase: CGFloat = 0   // the height of its tap; a long hold floats it a little higher

    var isSeparator: Bool { subrole == "AXSeparatorDockItem" }
    var jumpable: Bool { !isSeparator && icon != nil && !leaving }

    init(key: String, item: DockItem, cell: CGRect, icon: NSImage?, seed: Int, ceiling: CGFloat) {
        self.key = key
        subrole = item.subrole
        element = item.element
        title = item.title
        running = item.running == "true"
        badge = item.badge
        self.icon = icon
        x = cell.minX
        targetX = cell.minX
        width = cell.width
        self.seed = seed
        rest = 0.012 * Double(seed % 5)
        gain = 0.91 + 0.18 * CGFloat((seed * 7 + 3) % 11) / 10
        func hash(_ k: Int) -> CGFloat { CGFloat((seed * 7919 + k * 104729 + 13) % 1000) / 999 * 2 - 1 }   // -1 ... 1
        taste = (0..<4).map { 1 + Physics.tasteJitter * hash($0 + 1) }
        weight = 1 + Physics.weightJitter * hash(9)
        self.ceiling = ceiling
    }
}

/// Black silhouette with the icon's exact shape, used as the shadow it leaves on the Dock.
func makeShadow(from icon: NSImage, pixels: Int = 256) -> NSImage? {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = NSRect(x: 0, y: 0, width: pixels, height: pixels)
    icon.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
    NSColor.black.setFill()
    r.fill(using: .sourceAtop)
    NSGraphicsContext.restoreGraphicsState()
    let img = NSImage(size: NSSize(width: pixels / 2, height: pixels / 2))
    img.addRepresentation(rep)
    return img
}

/// Where the Dock is, in Cocoa coordinates (origin bottom-left of the main screen).
struct DockLayout {
    let cellY: CGFloat
    let cellH: CGFloat
    let glass: CGRect
    let realVisible: Bool       // false when the real Dock is hidden (auto-hide)
    let realFrame: CGRect?      // the real Dock list, screen coordinates (origin top-left)
    let items: [(item: DockItem, cell: CGRect)]

    static func read(screenHeight H: CGFloat) -> DockLayout? {
        guard let data = DockProbe.readItems(), !data.items.isEmpty else { return nil }
        let rects = data.items.compactMap { $0.rect }
        guard !rects.isEmpty else { return nil }
        // the smallest cell: magnification only ever makes the ones under the pointer taller
        let itemRects = data.items.filter { $0.subrole != "AXSeparatorDockItem" }.compactMap { $0.rect }
        let cellH = (itemRects.isEmpty ? rects : itemRects).map { $0.height }.min() ?? 89
        let minY = rects.map { $0.minY }.min() ?? H
        let topY: CGFloat = minY < H - 1 ? minY : H - cellH - 10     // hidden Dock: derive from the screen
        let cocoaY = H - topY - cellH
        var glass: CGRect
        let gh = Geometry.glassHeight ?? cellH
        let gy = cocoaY - Geometry.glassBelow
        if let l = data.list {
            glass = CGRect(x: l.minX + Geometry.glassLeft, y: gy,
                           width: l.width - Geometry.glassLeft + Geometry.glassRight, height: gh)
        } else {
            let minX = rects.map { $0.minX }.min() ?? 0
            let maxX = rects.map { $0.maxX }.max() ?? 0
            glass = CGRect(x: minX - 8, y: gy, width: maxX - minX + 16, height: gh)
        }
        var items: [(item: DockItem, cell: CGRect)] = []
        for it in data.items {
            guard let r = it.rect else { continue }
            items.append((item: it, cell: CGRect(x: r.minX, y: cocoaY, width: r.width, height: cellH)))
        }
        return DockLayout(cellY: cocoaY, cellH: cellH, glass: glass, realVisible: minY < H - 1,
                          realFrame: data.list, items: items)
    }
}

/// A soft horizontal edge used as a layer mask: the layer shows below the edge (or above it, keepAbove).
final class WipeMask {
    let layer = CALayer()
    private let solid = CALayer()
    private let edge = CAGradientLayer()
    private let top = CALayer()
    let keepAbove: Bool

    init(keepAbove: Bool) {
        self.keepAbove = keepAbove
        solid.backgroundColor = NSColor.black.cgColor
        let on = NSColor.black.cgColor, off = NSColor.clear.cgColor
        edge.colors = keepAbove ? [off, on] : [on, off]      // listed from the bottom up
        edge.startPoint = CGPoint(x: 0.5, y: 0)
        edge.endPoint = CGPoint(x: 0.5, y: 1)
        top.backgroundColor = NSColor.black.cgColor
        layer.addSublayer(solid)
        layer.addSublayer(edge)
        layer.addSublayer(top)
    }

    /// y: the edge, in the masked layer's own coordinates (origin bottom-left).
    /// keepFrom: everything above this stays shown whatever the edge (keepAbove == false only).
    func set(y rawY: CGFloat, feather f: CGFloat, size: CGSize, keepFrom: CGFloat? = nil) {
        let y = min(max(rawY, -2 * f), size.height + 2 * f)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = CGRect(origin: .zero, size: size)
        edge.frame = CGRect(x: 0, y: y - f, width: size.width, height: 2 * f)
        if keepAbove {
            solid.frame = CGRect(x: 0, y: y + f, width: size.width, height: max(0, size.height - y - f))
        } else {
            solid.frame = CGRect(x: 0, y: 0, width: size.width, height: max(0, y - f))
        }
        if let k = keepFrom, !keepAbove, k < y + f {
            top.frame = CGRect(x: 0, y: max(k, y - f), width: size.width, height: max(0, size.height - max(k, y - f)))
        } else {
            top.frame = .zero
        }
        CATransaction.commit()
    }
}

// MARK: - Replica drawing

class IconsView: NSView {
    var tiles: [DockTile] = []
    var iconSize: CGFloat = 64
    var cellY: CGFloat = 0
    var cellH: CGFloat = 89
    var slide: CGFloat = 0            // how far the whole Dock is pushed down (0 = resting)
    var hovered: DockTile?
    var offset = CGPoint.zero         // bass shake and thump
    var iconAlpha: CGFloat = 1        // icons, dots, badges, shadows (not the name label)

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func cellRect(_ t: DockTile) -> NSRect {
        NSRect(x: t.x + offset.x, y: cellY - slide + offset.y, width: t.width, height: cellH)
    }

    /// The icon as drawn: grows in when added, squashes and stretches around its bottom edge.
    func iconRect(_ t: DockTile) -> NSRect {
        let cell = cellRect(t)
        let size = iconSize * t.appear
        let w = size * (1 + 0.5 * t.squash)
        let h = size * (1 - t.squash)
        let bottom = cell.maxY - Geometry.iconTop - iconSize + (iconSize - size) / 2 + t.y
        return NSRect(x: cell.midX + Geometry.iconDX - w / 2, y: bottom, width: w, height: h)
    }

    /// Where the icon sits at rest (no lift, no squash).
    func restRect(_ t: DockTile) -> NSRect {
        let cell = cellRect(t)
        let size = iconSize * t.appear
        return NSRect(x: cell.midX + Geometry.iconDX - size / 2, y: cell.maxY - Geometry.iconTop - iconSize + (iconSize - size) / 2,
                      width: size, height: size)
    }

    // MARK: drawing, by layers
    //
    // Every icon, shadow, dot and badge is a layer of its own, moved and squashed by the window server (the
    // graphics card). Nothing is painted again from frame to frame: only places and sizes change. (Painting
    // the whole strip of the screen anew for every frame, as before, held the dance at about 75 frames a
    // second on a 120 Hz screen.)

    private final class Parts {
        let shadow = CALayer(), icon = CALayer(), light = CALayer(), dot = CALayer(), badge = CALayer(), line = CALayer()
        var dim: CALayer?
        var tint: CALayer?
        weak var shownIcon: NSImage?
        weak var shownShadow: NSImage?
        var badgeKey = ""
        var badgeSize = CGSize.zero
    }
    private var parts: [ObjectIdentifier: Parts] = [:]
    private let shadowsLayer = CALayer(), mainLayer = CALayer()
    private var layersReady = false

    private func makeParts(scale: CGFloat) -> Parts {
        let p = Parts()
        for l in [p.shadow, p.icon, p.light, p.dot, p.badge, p.line] {
            l.contentsGravity = .resize
            l.contentsScale = scale
            l.actions = ["position": NSNull(), "bounds": NSNull(), "opacity": NSNull(), "contents": NSNull(),
                         "hidden": NSNull(), "shadowOpacity": NSNull(), "zPosition": NSNull()]
        }
        p.icon.shadowColor = NSColor.white.cgColor
        p.icon.shadowOffset = .zero
        p.icon.shadowRadius = 9
        p.icon.shadowOpacity = 0
        p.light.compositingFilter = "plusL"
        p.light.isHidden = true
        p.dot.backgroundColor = NSColor.white.cgColor
        p.dot.cornerRadius = 2
        p.line.backgroundColor = NSColor.white.cgColor
        shadowsLayer.addSublayer(p.shadow)
        for l in [p.icon, p.light, p.dot, p.badge, p.line] { mainLayer.addSublayer(l) }
        return p
    }

    /// A badge: a count (the red pill) or, for an app handed over from another device, that device's sign
    /// in a white circle (the Dock reports it as a symbol's name, like "com.apple.iphone-14-pro-1").
    static func deviceSymbol(_ badge: String) -> String? {
        let b = badge.lowercased()
        guard b.count > 6, b.contains("."), b.rangeOfCharacter(from: .letters) != nil else { return nil }
        if b.contains("ipad") { return "ipad" }
        if b.contains("watch") { return "applewatch" }
        if b.contains("iphone") { return "iphone" }
        if b.contains("macbook") || b.contains("laptop") { return "laptopcomputer" }
        if b.contains("mac") || b.contains("desktop") { return "desktopcomputer" }
        if b.contains("vision") { return "visionpro" }
        return "iphone"
    }

    /// Paint into a bitmap of exactly the screen's pixels.
    private static func raster(_ size: CGSize, scale: CGFloat, _ paint: (NSRect) -> Void) -> CGImage? {
        let w = max(1, Int((size.width * scale).rounded(.up))), h = max(1, Int((size.height * scale).rounded(.up)))
        guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        cg.scaleBy(x: scale, y: scale)
        let old = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
        paint(NSRect(origin: .zero, size: size))
        NSGraphicsContext.current = old
        return cg.makeImage()
    }

    /// The image's best version for this many points on this screen.
    private static func pixels(of image: NSImage, points: CGFloat, scale: CGFloat) -> CGImage? {
        var r = CGRect(x: 0, y: 0, width: points * scale, height: points * scale)
        return image.cgImage(forProposedRect: &r, context: nil, hints: nil)
    }

    private func badgeImage(_ text: String, d0: CGFloat, scale: CGFloat) -> (CGImage?, CGSize) {
        if let symbol = IconsView.deviceSymbol(text) {
            let size = CGSize(width: d0, height: d0)
            let img = IconsView.raster(size, scale: scale) { r in
                NSColor.white.setFill()
                NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5)).fill()
                if let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: d0 * 0.56, weight: .medium)
                        .applying(.init(paletteColors: [NSColor(white: 0.2, alpha: 1)]))) {
                    let s = sym.size
                    sym.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
                }
            }
            return (img, size)
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: d0 * Metrics.badgeFontSize / Metrics.badgeDiameter, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let str = text as NSString
        let ts = str.size(withAttributes: attrs)
        let size = CGSize(width: max(d0, ts.width + d0 * 0.36), height: d0)
        let img = IconsView.raster(size, scale: scale) { r in
            NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 1).setFill()
            NSBezierPath(roundedRect: r, xRadius: d0 / 2, yRadius: d0 / 2).fill()
            str.draw(at: NSPoint(x: r.midX - ts.width / 2, y: r.midY - ts.height / 2), withAttributes: attrs)
        }
        return (img, size)
    }

    /// Put every layer where its tile is now. Called once a frame.
    func render() {
        wantsLayer = true
        guard let host = layer else { return }
        let scale = window?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !layersReady {
            layersReady = true
            host.addSublayer(shadowsLayer)
            host.addSublayer(mainLayer)
        }
        shadowsLayer.frame = bounds
        mainLayer.frame = bounds
        var alive = Set<ObjectIdentifier>()
        for (i, t) in tiles.enumerated() {
            let id = ObjectIdentifier(t)
            alive.insert(id)
            let p: Parts
            if let q = parts[id] { p = q } else { p = makeParts(scale: scale); parts[id] = p }
            let z = CGFloat(i) * 4
            let cell = cellRect(t)
            if t.isSeparator {
                p.line.isHidden = false
                p.line.zPosition = z
                p.line.opacity = Float(0.28 * t.appear * iconAlpha)
                p.line.frame = CGRect(x: cell.midX - 0.5, y: cell.minY + 8.6, width: 1, height: max(0, cell.height - 26.7))
                p.shadow.isHidden = true; p.icon.isHidden = true; p.light.isHidden = true
                p.dot.isHidden = true; p.badge.isHidden = true; p.dim?.isHidden = true; p.tint?.isHidden = true
                continue
            }
            p.line.isHidden = true
            // the shadow: the icon's silhouette stays on the Dock while the icon is in the air
            if t.y > 0.5, let sh = t.shadow {
                if p.shownShadow !== sh { p.shadow.contents = IconsView.pixels(of: sh, points: iconSize, scale: scale); p.shownShadow = sh }
                p.shadow.isHidden = false
                p.shadow.frame = restRect(t)
                p.shadow.opacity = Float(min(1, t.y / 8) * Physics.shadowAlpha * t.appear * iconAlpha)
            } else {
                p.shadow.isHidden = true
            }
            // the icon
            let r = iconRect(t)
            if let icon = t.icon, t.appear > 0.01 {
                if p.shownIcon !== icon {
                    let px = IconsView.pixels(of: icon, points: iconSize, scale: scale)
                    p.icon.contents = px
                    p.light.contents = px
                    p.dim?.mask?.contents = px
                    p.tint?.mask?.contents = px
                    p.shownIcon = icon
                }
                p.icon.isHidden = false
                p.icon.zPosition = z
                p.icon.frame = r
                p.icon.opacity = Float(t.appear * iconAlpha)
                // A note of a loop plays this icon: a moment of that loop's colour, on the icon and around it.
                if t.flash > 0.02 {
                    let c = NSColor(srgbRed: t.flashColor.0, green: t.flashColor.1, blue: t.flashColor.2, alpha: 1).cgColor
                    let tint: CALayer
                    if let l = p.tint { tint = l } else {
                        tint = CALayer()
                        tint.compositingFilter = "plusL"
                        let m = CALayer()
                        m.contentsGravity = .resize
                        m.contents = p.icon.contents
                        tint.mask = m
                        mainLayer.addSublayer(tint)
                        p.tint = tint
                    }
                    tint.isHidden = false
                    tint.backgroundColor = c
                    tint.zPosition = z + 0.7
                    tint.frame = r
                    tint.mask?.frame = tint.bounds
                    tint.opacity = Float(0.55 * t.flash * iconAlpha)
                    if t.glow <= 0.01 {
                        p.icon.shadowColor = c
                        p.icon.shadowOpacity = Float(0.95 * t.flash)
                    }
                } else {
                    p.tint?.isHidden = true
                }
                if t.glow > 0.01 {                       // hovered: a soft white glow, wherever it flies
                    p.icon.shadowColor = NSColor.white.cgColor
                    p.icon.shadowOpacity = Float(0.9 * t.glow)
                    p.light.isHidden = false
                    p.light.zPosition = z + 0.5
                    p.light.frame = r
                    p.light.opacity = Float(0.16 * t.glow * iconAlpha)
                } else {
                    if t.flash <= 0.02, p.icon.shadowOpacity != 0 { p.icon.shadowOpacity = 0 }
                    p.light.isHidden = true
                }
                if t.pressed {                           // the real Dock darkens a pressed icon
                    let dim: CALayer
                    if let d = p.dim { dim = d } else {
                        dim = CALayer()
                        dim.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
                        let m = CALayer()
                        m.contentsGravity = .resize
                        m.contents = p.icon.contents
                        dim.mask = m
                        mainLayer.addSublayer(dim)
                        p.dim = dim
                    }
                    dim.isHidden = false
                    dim.zPosition = z + 1
                    dim.frame = r
                    dim.mask?.frame = dim.bounds
                } else {
                    p.dim?.isHidden = true
                }
            } else {
                p.icon.isHidden = true; p.light.isHidden = true; p.dim?.isHidden = true; p.tint?.isHidden = true
            }
            // the dot of a running app
            if t.running {
                p.dot.isHidden = false
                p.dot.zPosition = z + 2
                p.dot.opacity = Float(0.8 * t.appear * iconAlpha)
                p.dot.frame = CGRect(x: cell.midX - 2, y: cell.minY + Metrics.dotFromBottom - 2, width: 4, height: 4)
            } else {
                p.dot.isHidden = true
            }
            // the badge: where and how big the real Dock draws it (found in its picture), else the defaults
            // scaled to this Dock's size. It rides with the icon.
            if let b = t.badge, !b.isEmpty, t.appear > 0.5, iconAlpha > 0.5 {
                let rest = restRect(t).offsetBy(dx: 0, dy: t.y)
                let d0: CGFloat, cx: CGFloat, cy: CGFloat
                if let g = Geometry.badge {
                    d0 = g.d * rest.width
                    cx = systemIsRTL ? rest.maxX - g.x * rest.width : rest.minX + g.x * rest.width
                    cy = rest.maxY - g.y * rest.height
                } else {
                    let k = min(1.35, max(0.45, cellH / 89))     // (the defaults were for a Dock about this size)
                    d0 = Metrics.badgeDiameter * k
                    cx = systemIsRTL ? cell.midX - Metrics.badgeCenterDX * k : cell.midX + Metrics.badgeCenterDX * k
                    cy = cell.maxY - Metrics.badgeCenterFromTop * k + t.y
                }
                let key = b + String(format: "|%.1f", Double(d0))
                if p.badgeKey != key {
                    let made = badgeImage(b, d0: d0, scale: scale)
                    p.badge.contents = made.0
                    p.badgeSize = made.1
                    p.badgeKey = key
                }
                p.badge.isHidden = false
                p.badge.zPosition = z + 3
                p.badge.frame = CGRect(x: cx - p.badgeSize.width / 2, y: cy - p.badgeSize.height / 2,
                                       width: p.badgeSize.width, height: p.badgeSize.height)
            } else {
                p.badge.isHidden = true
            }
        }
        if parts.count != alive.count {
            for (id, p) in parts where !alive.contains(id) {
                for l in [p.shadow, p.icon, p.light, p.dot, p.badge, p.line] { l.removeFromSuperlayer() }
                p.dim?.removeFromSuperlayer()
                p.tint?.removeFromSuperlayer()
                parts[id] = nil
            }
        }
        CATransaction.commit()
    }
}

/// The name label of the Dock (macOS 26): a translucent bubble with a small point in the middle of its
/// lower edge, over the icon's place in the Dock (it never follows a jump). It is real material, blurring
/// what is behind it, light or dark with the system.
final class NameBubble: NSView {
    static let tipHeight: CGFloat = 7, tipHalf: CGFloat = 8, radius: CGFloat = 8
    private let effect = NSVisualEffectView()
    private let text = NSTextField(labelWithString: "")
    private let rim = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        effect.material = .toolTip
        effect.blendingMode = .behindWindow
        effect.state = .active
        addSubview(effect)
        text.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        text.textColor = .labelColor
        text.alignment = .center
        text.lineBreakMode = .byClipping
        addSubview(text)
        rim.fillColor = nil
        rim.lineWidth = 0.5
        layer?.addSublayer(rim)
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 6
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The outline: the rounded box and its point, as one shape (tip at the bottom middle, at y = 0).
    static func outline(_ size: NSSize) -> NSBezierPath {
        let r = radius, x0: CGFloat = 0, x1 = size.width, y0 = tipHeight, y1 = size.height, mx = size.width / 2
        let p = NSBezierPath()
        p.move(to: NSPoint(x: mx - tipHalf, y: y0))
        p.appendArc(from: NSPoint(x: x0, y: y0), to: NSPoint(x: x0, y: y1), radius: r)
        p.appendArc(from: NSPoint(x: x0, y: y1), to: NSPoint(x: x1, y: y1), radius: r)
        p.appendArc(from: NSPoint(x: x1, y: y1), to: NSPoint(x: x1, y: y0), radius: r)
        p.appendArc(from: NSPoint(x: x1, y: y0), to: NSPoint(x: mx, y: y0), radius: r)
        p.line(to: NSPoint(x: mx + tipHalf, y: y0))
        p.curve(to: NSPoint(x: mx, y: 0), controlPoint1: NSPoint(x: mx + tipHalf * 0.45, y: y0),
                controlPoint2: NSPoint(x: mx + 1.6, y: 1.2))
        p.curve(to: NSPoint(x: mx - tipHalf, y: y0), controlPoint1: NSPoint(x: mx - 1.6, y: 1.2),
                controlPoint2: NSPoint(x: mx - tipHalf * 0.45, y: y0))
        p.close()
        return p
    }

    /// Show `title` with the point of the bubble at `tip`.
    func show(_ title: String, tip: NSPoint) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if text.stringValue != title || isHidden {
            text.stringValue = title
            let ts = text.intrinsicContentSize
            let w = ceil(ts.width + 22), boxH = ceil(ts.height + 9)
            let size = NSSize(width: w, height: boxH + NameBubble.tipHeight)
            setFrameSize(size)
            effect.frame = bounds
            let path = NameBubble.outline(size)
            effect.maskImage = NSImage(size: size, flipped: false) { _ in
                NSColor.black.setFill(); path.fill(); return true
            }
            text.frame = NSRect(x: 0, y: NameBubble.tipHeight + (boxH - ts.height) / 2, width: w, height: ts.height)
            let cg = path.cgPath
            rim.frame = bounds
            rim.path = cg
            layer?.shadowPath = cg
        }
        rim.strokeColor = NSColor(white: dark ? 1 : 0, alpha: dark ? 0.18 : 0.10).cgColor
        layer?.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.30 : 0.14).cgColor
        setFrameOrigin(NSPoint(x: (tip.x - bounds.width / 2).rounded(), y: tip.y.rounded()))
        isHidden = false
    }

    func hide() { isHidden = true }
}

/// The piano's volume (+ and minus), shown the way macOS shows its own: a dark rounded capsule with a speaker
/// (its waves following the level) and a bar. It fades in once and stays steady while the keys are used
/// (no blinking on quick presses), the bar moving at once to each step; then it fades away.
/// delete shows it too, with a round ear badge beside it: the ear is crossed out when the listening stops
/// and the line draws back when it starts again.
final class VolumeBar: NSView {
    static let capsuleWidth: CGFloat = 236
    static let height: CGFloat = 40
    private let earShown = true                             // the ear is always beside the bar, as it is now
    private var listening = true
    private var slash: CGFloat = 0, slashV: CGFloat = 0     // 0 ear on … 1 crossed out
    private var earPop: CGFloat = 0, earPopV: CGFloat = 0
    /// A new session of the mode: listening again, the ear plain (no animation).
    func resetListening() { listening = true; slash = 0; slashV = 0 }
    func showListening(_ on: Bool, volume: Float) {
        listening = on
        earPopV += 5
        show(volume)
    }
    private var value: CGFloat = -1, velocity: CGFloat = 0, target: CGFloat = 0.7
    private var lastUse: Double = -10
    private var opacity: CGFloat = 0
    private var thick: CGFloat = 0                    // 0 resting … 1 in use (the bar swells a little)
    private var stretch: CGFloat = 0, stretchV: CGFloat = 0, stretchSide: CGFloat = 1
    var holding = false
    /// pushedPast: ±1 when a key pushes beyond the end (the bar gives a little, like rubber).
    func show(_ v: Float, pushedPast: Int = 0) {
        target = CGFloat(v)
        if value < 0 || opacity < 0.05 { value = target; velocity = 0 }
        lastUse = CACurrentMediaTime()
        if pushedPast != 0 { stretchSide = CGFloat(pushedPast); stretchV += 6 }
    }
    /// Called every frame (60 a second).
    func tick() {
        let dt: CGFloat = 1.0 / 60
        let age = CACurrentMediaTime() - lastUse
        let want: CGFloat = age < 1.2 || holding ? 1 : 0
        opacity += (want - opacity) * (want > opacity ? 0.35 : 0.12)
        if opacity < 0.004 { opacity = 0 }
        let sAccEar = 260 * ((listening ? 0 : 1) - slash) - 24 * slashV
        slashV += sAccEar * dt
        slash += slashV * dt
        let pAcc = -300 * earPop - 18 * earPopV
        earPopV += pAcc * dt
        earPop += earPopV * dt
        if abs(alphaValue - opacity) > 0.002 { alphaValue = opacity }
        isHidden = opacity == 0
        // the fill follows on a soft spring (no steps, no snapping)
        let acc = 210 * (target - value) - 27 * velocity
        velocity += acc * dt
        value += velocity * dt
        if abs(value - target) < 0.0008 && abs(velocity) < 0.002 { value = target; velocity = 0 }
        thick += ((age < 0.5 || holding ? 1 : 0) - thick) * 0.18
        let sAcc = -260 * stretch - 20 * stretchV
        stretchV += sAcc * dt
        stretch += stretchV * dt
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        // the rubber band: the capsule lengthens a touch toward the pushed end, and thins
        let sx = 1 + 0.06 * max(0, stretch), sy = 1 - 0.12 * max(0, stretch)
        var r = NSRect(x: 0, y: 0, width: VolumeBar.capsuleWidth, height: bounds.height).insetBy(dx: 1, dy: 1)
        if earShown { drawEar(NSRect(x: VolumeBar.capsuleWidth + 8, y: 0, width: bounds.height, height: bounds.height)) }
        let w = r.width * sx, h = r.height * sy
        r = NSRect(x: stretchSide > 0 ? r.minX : r.maxX - w, y: r.midY - h / 2, width: w, height: h)
        let capsule = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor(white: 0.08, alpha: 0.55).setFill(); capsule.fill()
        NSColor(white: 1, alpha: 0.14).setStroke(); capsule.lineWidth = 0.75; capsule.stroke()
        let name = target <= 0.001 ? "speaker.slash.fill" : target < 0.34 ? "speaker.wave.1.fill"
                 : target < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        let iconBox = NSRect(x: r.minX + 13, y: r.midY - 9, width: 27, height: 18)
        if let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold).applying(.init(paletteColors: [.white]))) {
            let sz = sym.size
            sym.draw(in: NSRect(x: iconBox.minX, y: iconBox.midY - sz.height / 2, width: sz.width, height: sz.height))
        }
        let th = 7 + 3 * thick
        let track = NSRect(x: iconBox.maxX + 6, y: r.midY - th / 2, width: r.maxX - 16 - (iconBox.maxX + 6), height: th)
        NSColor(white: 1, alpha: 0.22).setFill()
        NSBezierPath(roundedRect: track, xRadius: th / 2, yRadius: th / 2).fill()
        let v = min(1, max(0, value))
        if v > 0.001 {
            let fill = NSRect(x: track.minX, y: track.minY, width: max(th, track.width * v), height: th)
            NSColor(white: 1, alpha: 0.95).setFill()
            NSBezierPath(roundedRect: fill, xRadius: th / 2, yRadius: th / 2).fill()
        }
    }

    /// The ear badge: a dark circle like the capsule, the ear in it, and the line that crosses it out.
    private func drawEar(_ box: NSRect) {
        let k = 1 + 0.08 * earPop
        let d = (box.height - 2) * k
        let c = NSRect(x: box.midX - d / 2, y: box.midY - d / 2, width: d, height: d)
        let circle = NSBezierPath(ovalIn: c)
        NSColor(white: 0.08, alpha: 0.55).setFill(); circle.fill()
        NSColor(white: 1, alpha: 0.14).setStroke(); circle.lineWidth = 0.75; circle.stroke()
        let s = min(1, max(0, slash))
        if let sym = NSImage(systemSymbolName: "ear.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16 * k, weight: .semibold)
                .applying(.init(paletteColors: [NSColor(white: 1, alpha: 1 - 0.5 * s)]))) {
            let sz = sym.size
            sym.draw(in: NSRect(x: c.midX - sz.width / 2, y: c.midY - sz.height / 2, width: sz.width, height: sz.height))
        }
        guard s > 0.01 else { return }
        // the line grows from top left to bottom right, with a dark edge cut into the ear (like speaker.slash)
        let a = NSPoint(x: c.minX + d * 0.27, y: c.maxY - d * 0.27)
        let b = NSPoint(x: a.x + (d * 0.46) * s, y: a.y - (d * 0.46) * s)
        let cut = NSBezierPath(); cut.move(to: a); cut.line(to: b)
        cut.lineCapStyle = .round
        cut.lineWidth = 4.2
        NSColor(white: 0.08, alpha: 0.9).setStroke(); cut.stroke()
        cut.lineWidth = 1.8
        NSColor(white: 1, alpha: 0.95).setStroke(); cut.stroke()
    }
}

/// Draws nothing itself: places the name bubble over the hovered icon's place in the Dock. The view
/// covers only what is above the glass and clips there, so when the pointer leaves an icon its name slides
/// down behind the Dock, as the Dock's own label does when the Dock hides, at the same speed.
final class NameLabelView: IconsView {
    let bubble = NameBubble(frame: .zero)
    var floorY: CGFloat = 0                     // the glass's top edge, in the window's coordinates
    var fallDistance: CGFloat = 100             // how far the Dock goes in one hide, and…
    var fallSeconds: Double = Metrics.slideOutSeconds   // …in how long (the drop follows the same curve)
    var extraDrop: CGFloat = 0                  // while the whole Dock slides away
    private var lastTitle: String?
    private var lastTip = NSPoint.zero
    private var fallStart: Double?

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        addSubview(bubble)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var hovered: DockTile? { didSet { if hovered !== oldValue { place() } } }
    override func draw(_ dirtyRect: NSRect) {}

    /// Called every frame (and when the hovered icon changes).
    func place() {
        if let sup = superview {
            let f = NSRect(x: 0, y: floorY, width: sup.bounds.width, height: max(0, sup.bounds.height - floorY))
            if frame != f { frame = f }
        }
        if let h = hovered, !h.isSeparator, h.appear > 0.5, !h.title.isEmpty, h.title != "-" {
            let r = restRect(h)
            fallStart = nil
            lastTitle = h.title
            lastTip = NSPoint(x: r.midX, y: r.maxY + Metrics.labelGap - extraDrop)
            bubble.show(h.title, tip: NSPoint(x: lastTip.x, y: lastTip.y - frame.minY))
            return
        }
        guard let title = lastTitle else { bubble.hide(); return }
        let now = CACurrentMediaTime()
        if fallStart == nil { fallStart = now }
        let t = (now - (fallStart ?? now)) / max(0.05, fallSeconds)
        let drop = fallDistance * CGFloat(t * t * t)            // the Dock's own hiding curve
        let tipY = lastTip.y - drop
        if tipY + bubble.bounds.height < floorY - 1 {           // all of it behind the Dock now
            lastTitle = nil
            fallStart = nil
            bubble.hide()
            return
        }
        bubble.show(title, tip: NSPoint(x: lastTip.x, y: tipY - frame.minY))
    }
}

/// The window's content: receives clicks (only where the Dock or a flying icon is; elsewhere the
/// window lets the mouse through) and hands them to the controller.
final class DockRootView: NSView {
    var onPress: ((NSPoint) -> Void)?
    var onRelease: ((NSPoint) -> Void)?
    var onMenu: ((NSPoint) -> Void)?
    var onScroll: ((NSEvent) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { onMenu?(event.locationInWindow) } else { onPress?(event.locationInWindow) }
    }
    override func mouseUp(with event: NSEvent) { onRelease?(event.locationInWindow) }
    override func rightMouseDown(with event: NSEvent) { onMenu?(event.locationInWindow) }
    override func scrollWheel(with event: NSEvent) { onScroll?(event) }
}


/// One frame of what the menu-bar icon hears.
struct MeterFrame {
    var level: CGFloat = 0
    var env: [CGFloat] = [0, 0, 0, 0]
    var spec: [CGFloat] = []
    var taps: [CGFloat] = []
    var held: [CGFloat] = []
}

// MARK: - The real Dock: hide it under the replica, bring it back on exit

enum RealDock {
    private typealias GetFn = @convention(c) () -> UInt8
    private typealias SetFn = @convention(c) (UInt8) -> Void
    private static let handle = UnsafeMutableRawPointer(bitPattern: -2)      // RTLD_DEFAULT
    private static let restoreKey = "restoreDockAutohideTo"

    /// The Dock's own auto-hide switch (the same one as in System Settings), read live.
    static var autohide: Bool {
        if let s = dlsym(handle, "CoreDockGetAutoHideEnabled") {
            return unsafeBitCast(s, to: GetFn.self)() != 0
        }
        return UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide") ?? false
    }

    /// Animated, no Dock restart. Falls back to System Events if the system call is missing.
    static func setAutohide(_ on: Bool) {
        if let s = dlsym(handle, "CoreDockSetAutoHideEnabled") {
            unsafeBitCast(s, to: SetFn.self)(on ? 1 : 0)
            return
        }
        let src = "tell application \"System Events\" to set autohide of dock preferences to \(on)"
        var err: NSDictionary?
        NSAppleScript(source: src)?.executeAndReturnError(&err)
    }

    private static let originalKey = "dockAutohideOriginal"
    private static let legacyKey = "restoreDockAutohideTo"            // 0.9

    /// True while Docktave has the Dock's auto-hide set differently from the user's own choice.
    static var changed: Bool { UserDefaults.standard.object(forKey: originalKey) != nil }
    /// The user's own choice (valid while `changed`).
    static var original: Bool { UserDefaults.standard.bool(forKey: originalKey) }

    /// Switch auto-hide, remembering the user's own setting the first time (survives a crash).
    static func change(to on: Bool) {
        if !changed { UserDefaults.standard.set(autohide, forKey: originalKey) }
        setAutohide(on)
    }

    /// Put the user's own setting back.
    static func restore() {
        if UserDefaults.standard.object(forKey: legacyKey) != nil {
            UserDefaults.standard.removeObject(forKey: legacyKey)
            if !changed { setAutohide(false) }
        }
        guard changed else { return }
        let o = original
        UserDefaults.standard.removeObject(forKey: originalKey)
        if autohide != o { setAutohide(o) }
    }

    /// The Dock bar itself (the widest Dock window at the Dock level), and whether it is really on the
    /// screen: in a full-screen app's Space the Dock is moved off the bottom edge.
    static func barWindow() -> (number: Int, onScreen: Bool)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let screenH = NSScreen.screens.first?.frame.height ?? 10000
        var best: (Int, CGFloat, Bool)? = nil
        for w in list {
            guard (w[kCGWindowOwnerName as String] as? String) == "Dock",
                  (w[kCGWindowLayer as String] as? Int) == dockLevel,
                  let num = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let width = b["Width"] as? CGFloat else { continue }
            let y = (b["Y"] as? CGFloat) ?? 0
            if best == nil || width > best!.1 { best = (num, width, y < screenH - 4) }
        }
        return best.map { (number: $0.0, onScreen: $0.2) }
    }

    /// Is a full-screen app showing (a window of a normal app covering the whole main screen)?
    static func fullScreenSpaceActive() -> Bool {
        guard let scr = NSScreen.screens.first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        let me = Int(getpid())
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? Int) != me,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let x = b["X"] as? CGFloat, let y = b["Y"] as? CGFloat,
                  let width = b["Width"] as? CGFloat, let height = b["Height"] as? CGFloat else { continue }
            if abs(x) < 1 && abs(y) < 1 && width >= scr.frame.width - 1 && height >= scr.frame.height - 1 { return true }
        }
        return false
    }

    /// The Dock is in auto-hide mode but showing (the pointer is on it): toggle so it slides away now.
    static func tuck() {
        setAutohide(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { setAutohide(true) }
    }
}

// MARK: - Glass: the same material the Dock uses

/// NSGlassEffectView has private material variants; number 2 is the one named "dock". Set through the
/// Objective-C runtime, only after checking the setter's exact signature, so a future macOS that renames
/// it just keeps the default glass instead of crashing.
enum GlassMaterial {
    private typealias IntSetter = @convention(c) (AnyObject, Selector, Int) -> Void
    private typealias ObjSetter = @convention(c) (AnyObject, Selector, AnyObject?) -> Void

    private static func method(_ obj: AnyObject, _ names: [String], argument: (String) -> Bool) -> (Selector, IMP)? {
        guard let cls = object_getClass(obj) else { return nil }
        for name in names {
            let sel = NSSelectorFromString(name)
            guard let m = class_getInstanceMethod(cls, sel), method_getNumberOfArguments(m) == 3 else { continue }
            let ret = method_copyReturnType(m)
            let retType = String(cString: ret)
            free(ret)
            guard retType == "v", let arg = method_copyArgumentType(m, 2) else { continue }
            let argType = String(cString: arg)
            free(arg)
            if argument(argType) { return (sel, method_getImplementation(m)) }
        }
        return nil
    }

    static func makeDockGlass(_ g: NSGlassEffectView) {
        if let found = method(g, ["set_variant:", "setVariant:"], argument: { $0 == "q" || $0 == "Q" }) {
            unsafeBitCast(found.1, to: IntSetter.self)(g, found.0, Metrics.glassVariant)
        }
        if let found = method(g, ["set_subvariant:", "setSubvariant:", "_setSubvariant:"], argument: { $0 == "@" }) {
            unsafeBitCast(found.1, to: ObjSetter.self)(g, found.0, "dock" as NSString)
        }
    }
}

// MARK: - Backdrop: what is really behind the Dock, so the real Dock can move away unseen

/// A still image of the screen behind the Dock area, with the Dock (and Docktave) left out.
/// Laid under the replica glass, it covers the real Dock while it hides and while it comes back,
/// and the glass refracts it exactly as the real glass refracts the desktop.
/// Needs Screen Recording permission; without it the replica works as before.
enum Backdrop {
    static func capture(region: CGRect, screenHeight: CGFloat, scale: CGFloat, keepDock: Bool = false,
                        completion: @escaping (CGImage?) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
            guard let content = content,
                  let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let me = getpid()
            let hidden = content.windows.filter { w in
                guard let app = w.owningApplication else { return false }
                if app.processID == me { return true }
                if keepDock { return false }
                // The Dock app also draws the desktop picture (negative layers): keep that, drop the rest.
                return app.bundleIdentifier == "com.apple.dock" && w.windowLayer >= 0
            }
            let filter = SCContentFilter(display: display, excludingWindows: hidden)
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = CGRect(x: region.minX, y: screenHeight - region.maxY, width: region.width, height: region.height)
            cfg.width = Int(region.width * scale)
            cfg.height = Int(region.height * scale)
            cfg.showsCursor = false
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { image, _ in
                DispatchQueue.main.async { completion(image) }
            }
        }
    }
}

/// The picture behind the Dock, frosted: blurred so much that it reads as the glass's own colour, not as a
/// window onto what is behind. So it needs no updating while things move behind the Dock.
enum Frost {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])
    static func apply(_ image: CGImage?, scale: CGFloat) -> CGImage? {
        guard let image = image else { return nil }
        let src = CIImage(cgImage: image)
        let out = src.clampedToExtent().applyingGaussianBlur(sigma: Double(14 * scale)).cropped(to: src.extent)
        return context.createCGImage(out, from: src.extent) ?? image
    }
}

// MARK: - Calibration: measure the real Dock, so the replica sits exactly on it

/// Captures the Dock's own window on its own (glass and icons, with transparency, nothing behind it) and
/// measures it: the glass outline and corner from the transparency, and each icon's exact size and place
/// by matching the app's icon image against the capture. Results are kept for the next launches.
enum Calibrator {
    struct Pixels {
        let w: Int, h: Int
        let data: [UInt8]          // RGBA, premultiplied, row 0 at the top
        func alpha(_ x: Int, _ y: Int) -> UInt8 { data[(y * w + x) * 4 + 3] }
        func gray(_ x: Int, _ y: Int) -> Float {
            let k = (y * w + x) * 4
            return (Float(data[k]) + Float(data[k + 1]) + Float(data[k + 2])) / 3
        }
    }

    static func pixels(_ image: CGImage) -> Pixels? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = data.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? Pixels(w: w, h: h, data: data) : nil
    }

    static func render(_ icon: NSImage, size s: Int) -> Pixels? {
        guard s > 4 else { return nil }
        var data = [UInt8](repeating: 0, count: s * s * 4)
        let ok: Bool = data.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            icon.draw(in: NSRect(x: 0, y: 0, width: s, height: s), from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        return ok ? Pixels(w: s, h: s, data: data) : nil
    }

    /// Normalised correlation of the icon's opaque pixels with the capture at (x0, y0). stride > 1 = coarse.
    static func score(_ img: Pixels, _ tpl: Pixels, _ x0: Int, _ y0: Int, stride st: Int) -> Float {
        guard x0 >= 0, y0 >= 0, x0 + tpl.w <= img.w, y0 + tpl.h <= img.h else { return -1 }
        var n: Float = 0, sa: Float = 0, sb: Float = 0, saa: Float = 0, sbb: Float = 0, sab: Float = 0
        var y = 0
        while y < tpl.h {
            var x = 0
            while x < tpl.w {
                if tpl.alpha(x, y) > 245 {
                    let a = tpl.gray(x, y), b = img.gray(x0 + x, y0 + y)
                    n += 1; sa += a; sb += b; saa += a * a; sbb += b * b; sab += a * b
                }
                x += st
            }
            y += st
        }
        guard n > 30 else { return -1 }
        let va = saa - sa * sa / n, vb = sbb - sb * sb / n
        guard va > 1, vb > 1 else { return -1 }
        return (sab - sa * sb / n) / sqrt(va * vb)
    }

    /// Measure and keep the results. `apply`: use them right away (otherwise from the next start).
    static func run(apply: Bool, completion: @escaping () -> Void) {
        guard let data = DockProbe.readItems(), let scr = NSScreen.screens.first else { completion(); return }
        let H = scr.frame.height
        let rects = data.items.compactMap { $0.rect }
        guard let topY = rects.map({ $0.minY }).min(), topY < H - 1, let list = data.list else { completion(); return }
        let cellsBottom = rects.map { $0.maxY }.max() ?? topY
        let cellH = data.items.filter { $0.subrole != "AXSeparatorDockItem" }.compactMap { $0.rect }.map { $0.height }.min() ?? 0
        let tile = CGFloat((UserDefaults(suiteName: "com.apple.dock")?.object(forKey: "tilesize") as? NSNumber)?.doubleValue ?? 64)
        let apps = data.items.filter { $0.subrole == "AXApplicationDockItem" && $0.path != nil && $0.rect != nil }
        let every = max(1, apps.count / 8)
        let picks = Swift.stride(from: 0, to: apps.count, by: every).map { apps[$0] }.prefix(8)
        let icons: [(CGRect, NSImage)] = picks.compactMap { it in
            guard let r = it.rect, let p = it.path else { return nil }
            return (r, NSWorkspace.shared.icon(forFile: p))
        }
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        // Where to look: the current estimates (fitted to this Dock size), so a very small or very big Dock is
        // searched around the right size and place, not around the default one.
        Geometry.fit(cell: cellH)
        let est = Estimate(size: Geometry.iconSize ?? tile, top: Geometry.iconTop, cell: cellH)
        // Whatever can't be measured this time keeps its estimate (never the defaults of another size).
        let fallback: [String: Double] = Geometry.current()
        let finish: ([String: Double]) -> Void = { values in
            DispatchQueue.main.async {
                if !values.isEmpty {
                    var v = fallback
                    for (k, x) in values { v[k] = x }
                    if cellH > 1 { v["cell"] = Double(cellH) }       // the Dock size these belong to
                    Geometry.store(v)
                    if apply { Geometry.load(); Geometry.fit(cell: cellH) }
                }
                completion()
            }
        }

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
            guard let content = content,
                  let bar = content.windows.filter({ $0.owningApplication?.bundleIdentifier == "com.apple.dock"
                                                     && $0.windowLayer == dockLevel })
                                           .max(by: { $0.frame.width < $1.frame.width }) else { finish([:]); return }
            let frame = bar.frame
            let cfg = SCStreamConfiguration()
            cfg.width = Int(frame.width * scr.backingScaleFactor)
            cfg.height = Int(frame.height * scr.backingScaleFactor)
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: bar), configuration: cfg) { image, _ in
                guard let image = image else { finish([:]); return }
                DispatchQueue.global(qos: .userInitiated).async {
                    finish(measure(image, frame: frame, list: list, cellsBottom: cellsBottom, est: est, icons: icons))
                }
            }
        }
    }

    struct Estimate { let size: CGFloat; let top: CGFloat; let cell: CGFloat }

    private static func measure(_ image: CGImage, frame: CGRect, list: CGRect, cellsBottom: CGFloat,
                                est: Estimate, icons: [(CGRect, NSImage)]) -> [String: Double] {
        guard let img = pixels(image) else { return [:] }
        let sx = CGFloat(img.w) / frame.width, sy = CGFloat(img.h) / frame.height
        var out: [String: Double] = [:]

        // 1. The glass: the rows that are mostly opaque (icons, badges and labels stick out less).
        var counts = [Int](repeating: 0, count: img.h)
        for y in 0..<img.h { var c = 0; for x in 0..<img.w where img.alpha(x, y) > 200 { c += 1 }; counts[y] = c }
        let maxCount = counts.max() ?? 0
        let rows = (0..<img.h).filter { counts[$0] > maxCount * 6 / 10 }
        if maxCount > 20, let top = rows.first, let bottom = rows.last, bottom - top > 10 {
            let mid = (top + bottom) / 2
            var left = 0, right = img.w - 1
            while left < img.w - 1 && img.alpha(left, mid) <= 128 { left += 1 }
            while right > 0 && img.alpha(right, mid) <= 128 { right -= 1 }
            // Corner: how far down from the top the left edge needs to reach its full width.
            var reach = 0
            for k in 0..<((bottom - top) / 2) {
                var x = left
                while x < img.w - 1 && img.alpha(x, top + k) <= 128 { x += 1 }
                if x - left <= 1 { reach = k; break }
            }
            let gMinX = frame.minX + CGFloat(left) / sx, gMaxX = frame.minX + CGFloat(right + 1) / sx
            let gTop = frame.minY + CGFloat(top) / sy, gBottom = frame.minY + CGFloat(bottom + 1) / sy
            out["glassLeft"] = Double(gMinX - list.minX)
            out["glassRight"] = Double(gMaxX - list.maxX)
            out["glassBelow"] = Double(gBottom - cellsBottom)
            out["glassHeight"] = Double(gBottom - gTop)
            // A continuous ("squircle") corner reaches about 1.53 x its radius.
            if reach > 0 { out["glassRadius"] = Double(min(44, max(8, CGFloat(reach) / sy / 1.528))) }
        }

        // 2. The icons: find each one's size and place by matching its own image.
        var sizes: [CGFloat] = [], tops: [CGFloat] = [], dxs: [CGFloat] = []
        for (cell, icon) in icons {
            var best: (score: Float, size: Int, x: Int, y: Int) = (-1, 0, 0, 0)
            let cx = (cell.midX - frame.minX) * sx
            let expectedTop = (cell.minY + est.top - frame.minY) * sy
            // coarse: around the estimate, wider (and in bigger steps) for a big Dock
            let spread: CGFloat = max(6, (est.size * 0.12).rounded())
            let step: CGFloat = spread > 8 ? 2 : 1
            let reachY = max(10, est.cell * 0.15)
            var templates: [Int: Pixels] = [:]
            for sizePt in Swift.stride(from: est.size - spread, through: est.size + spread, by: step) {
                let s = Int((sizePt * sx).rounded())
                guard let tpl = render(icon, size: s) else { continue }
                templates[s] = tpl
                for dy in Swift.stride(from: -Int(reachY * sy), through: Int(reachY * sy), by: 2) {
                    for dx in Swift.stride(from: -Int(6 * sx), through: Int(6 * sx), by: 2) {
                        let x0 = Int(cx.rounded()) + dx - s / 2, y0 = Int(expectedTop.rounded()) + dy
                        let sc = score(img, tpl, x0, y0, stride: 3)
                        if sc > best.score { best = (sc, s, x0, y0) }
                    }
                }
            }
            guard best.score > 0.5 else { continue }
            // fine
            var fine = best
            for ds in -3...3 {
                let s = best.size + ds
                guard let tpl = templates[s] ?? render(icon, size: s) else { continue }
                for dy in -2...2 {
                    for dx in -2...2 {
                        let x0 = best.x + dx - ds / 2, y0 = best.y + dy
                        let sc = score(img, tpl, x0, y0, stride: 1)
                        if sc > fine.score { fine = (sc, s, x0, y0) }
                    }
                }
            }
            guard fine.score > 0.6 else { continue }
            let size = CGFloat(fine.size) / sx
            sizes.append(size)
            tops.append(frame.minY + CGFloat(fine.y) / sy - cell.minY)
            dxs.append(frame.minX + (CGFloat(fine.x) + CGFloat(fine.size) / 2) / sx - cell.midX)
        }
        func median(_ a: [CGFloat]) -> Double { let s = a.sorted(); return Double(s[s.count / 2]) }
        if sizes.count >= 3 {
            out["iconSize"] = median(sizes)
            out["iconTop"] = median(tops)
            out["iconDX"] = median(dxs)
        }
        NSLog("Docktave calibration: \(out) from \(sizes.count) icons")
        return out
    }
}

// MARK: - Groove: the song's pulse, learnt from its kicks

/// Learns the beat period from recent kick-to-kick intervals (folded into 0.33...0.75 s, i.e. 80...180 BPM)
/// and how consistently the kicks follow it. Used only to weigh hits, never to invent them, so a wrong
/// guess can at most make a hit a little weaker.
struct GrooveLock {
    private var kicks: [Double] = []
    private var anchor: Double = 0
    private(set) var period: Double = 0
    private(set) var confidence: Double = 0

    mutating func kick(_ t: Double) {
        if let last = kicks.last, t - last < 0.2 { return }
        kicks.append(t)
        if kicks.count > 16 { kicks.removeFirst() }
        anchor = t
        guard kicks.count >= 5 else { confidence = 0; return }
        var iois: [Double] = []
        for i in 1..<kicks.count {
            var d = kicks[i] - kicks[i - 1]
            while d > 0.75 { d /= 2 }
            while d < 0.33 { d *= 2 }
            iois.append(d)
        }
        let p = iois.sorted()[iois.count / 2]
        period = p
        confidence = Double(iois.filter { abs($0 - p) < 0.08 * p }.count) / Double(iois.count)
    }

    /// nil while the groove is unclear; otherwise whether t sits on a beat subdivision (within 35 ms).
    func onGrid(_ t: Double, subdivision: Double) -> Bool? {
        guard confidence > 0.6, period > 0, t - anchor < 4 * period else { return nil }
        let step = period / subdivision
        let phase = (t - anchor) / step
        return abs(phase - phase.rounded()) * step < 0.035
    }
}

// MARK: - Real icons: the replica wears the real Dock's own pixels

enum RealIcons {
    /// Cut each icon out of a picture of the real Dock. Each icon is first found in the picture by matching
    /// its shape (around where the replica expects it, at its expected size and a pixel or two either way,
    /// since the Dock may draw it slightly differently), so the cut is exact. Then:
    ///  - the real pixels are kept a pixel inside the icon's own outline, and the app's own icon fills that
    ///    last pixel: no fringe of glass or wallpaper around the edge;
    ///  - a notification badge baked into the picture is found (its red, by where it sits) and cut away, the
    ///    app's own icon filling in under it: the replica draws its own badge, live, and a cleared badge
    ///    leaves no red behind. Where the real badge sat (relative to its icon) is kept, so the replica's
    ///    badge goes exactly there, at any Dock size.
    /// Returns how far, on average, the icons in the picture were from where the replica draws them
    /// (vertically, in points): not ~0 means the Dock was still moving.
    /// Where the icons were found in the picture against where the replica draws them (points; y down),
    /// and how big (as a part of the expected size): medians over all the icons.
    struct Found { let dx: CGFloat; let dy: CGFloat; let size: CGFloat }

    @discardableResult
    static func apply(_ image: CGImage, region: CGRect, tiles: [DockTile], rect: (DockTile) -> NSRect) -> Found? {
        guard let img = Calibrator.pixels(image) else { return nil }
        let sx = CGFloat(image.width) / region.width, sy = CGFloat(image.height) / region.height
        var offsets: [CGFloat] = [], dxs: [CGFloat] = [], sizes: [CGFloat] = []
        var badges: [(x: CGFloat, y: CGFloat, d: CGFloat)] = []
        typealias Match = (score: Float, x: Int, y: Int, s: Int, tpl: Calibrator.Pixels)
        // Where (and how big) an icon is in the picture. `sizes`: the size changes to try, in pixels.
        // This runs while the user waits for the Dock to rise, so it is kept cheap: the search samples a
        // fixed number of points whatever the icon's size (a big Dock costs no more than a small one), goes
        // from rough to exact, and nothing is rendered or searched twice.
        var coarse: [ObjectIdentifier: (x: Int, y: Int)] = [:]
        var rendered: [ObjectIdentifier: [Int: Calibrator.Pixels]] = [:]
        func template(_ t: DockTile, _ icon: NSImage, _ size: Int) -> Calibrator.Pixels? {
            let id = ObjectIdentifier(t)
            if let p = rendered[id]?[size] { return p }
            guard let p = Calibrator.render(icon, size: size) else { return nil }
            rendered[id, default: [:]][size] = p
            return p
        }
        func locate(_ t: DockTile, _ icon: NSImage, _ r: NSRect, sizes: [Int]) -> (Match, Int, Int, Int)? {
            let s0 = Int((r.width * sx).rounded())
            guard let tpl0 = template(t, icon, s0) else { return nil }
            let ex = Int(((r.minX - region.minX) * sx).rounded()), ey = Int(((region.maxY - r.maxY) * sy).rounded())
            // where (once per icon): rough, then closer, then exact
            var best: (x: Int, y: Int)
            if let c = coarse[ObjectIdentifier(t)] { best = c } else {
                let st = max(3, s0 / 20)                      // about 20 x 20 samples of the icon
                let hop = max(2, st / 2)
                var b: (score: Float, x: Int, y: Int) = (-1, ex, ey)
                for dy in Swift.stride(from: -Int(40 * sy), through: Int(12 * sy), by: hop) {
                    for dx in Swift.stride(from: -Int(8 * sx), through: Int(8 * sx), by: hop) {
                        let sc = Calibrator.score(img, tpl0, ex + dx, ey + dy, stride: st)
                        if sc > b.score { b = (sc, ex + dx, ey + dy) }
                    }
                }
                if hop > 2 {
                    let st2 = max(2, st / 2)
                    let c = b
                    // (the two passes score with different samples: start the closer pass from its own best)
                    var b2: (score: Float, x: Int, y: Int) = (-1, c.x, c.y)
                    for dy in Swift.stride(from: -hop, through: hop, by: 2) {
                        for dx in Swift.stride(from: -hop, through: hop, by: 2) {
                            let sc = Calibrator.score(img, tpl0, c.x + dx, c.y + dy, stride: st2)
                            if sc > b2.score { b2 = (sc, c.x + dx, c.y + dy) }
                        }
                    }
                    b = b2
                }
                best = (b.x, b.y)
                coarse[ObjectIdentifier(t)] = best
            }
            // exactly where, at each size tried (each centred on the same spot)
            var fine: Match = (-1, best.x, best.y, s0, tpl0)
            for dy in -1...1 { for dx in -1...1 {
                let sc = Calibrator.score(img, tpl0, best.x + dx, best.y + dy, stride: 1)
                if sc > fine.score { fine = (sc, best.x + dx, best.y + dy, s0, tpl0) }
            } }
            coarse[ObjectIdentifier(t)] = (fine.x, fine.y)
            let cx0 = fine.x * 2 + s0, cy0 = fine.y * 2 + s0                // doubled centre
            var out: Match = sizes.contains(0) ? fine : (-1, fine.x, fine.y, s0, tpl0)
            for ds in sizes where ds != 0 {
                let sz = s0 + ds
                guard let tp = template(t, icon, sz) else { continue }
                for dy in -1...1 { for dx in -1...1 {
                    let x0 = (cx0 - sz) / 2 + dx, y0 = (cy0 - sz) / 2 + dy
                    let sc = Calibrator.score(img, tp, x0, y0, stride: 1)
                    if sc > out.score { out = (sc, x0, y0, sz, tp) }
                } }
            }
            return (out, s0, ex, ey)
        }
        // The Dock draws every icon at one size: find it on a few of them (the median; five, spread along
        // the Dock, are enough), then cut every icon at that size. (Size by size, a flat icon like After
        // Effects' could match a pixel bigger or smaller, and its picture would come out scaled.)
        let candidates = tiles.filter { !$0.isSeparator && $0.icon != nil }
        let pick = max(1, candidates.count / 5)
        var deltas: [Int] = []
        for (i, t) in candidates.enumerated() where i % pick == 0 && deltas.count < 5 {
            guard let icon = t.icon, let m = locate(t, icon, rect(t), sizes: [-2, -1, 0, 1, 2]), m.0.score > 0.6 else { continue }
            deltas.append(m.0.s - m.1)
        }
        let ds = deltas.count >= 3 ? deltas.sorted()[deltas.count / 2] : 0

        for t in tiles where !t.isSeparator {
            guard let icon = t.icon else { continue }
            // (An app handed over from another device keeps its own clean icon: the Dock's picture of it has
            // the device's white sign on it, which the replica draws itself.)
            if let b = t.badge, IconsView.deviceSymbol(b) != nil { continue }
            let r = rect(t)
            guard let m = locate(t, icon, r, sizes: [ds]) else { continue }
            let fine = m.0, s0 = m.1, ex = m.2, ey = m.3
            guard fine.score > 0.6 else { continue }               // not found: keep the app's own icon
            let sz = fine.s
            offsets.append((CGFloat(fine.y * 2 + sz) - CGFloat(ey * 2 + s0)) / 2 / sy)
            dxs.append((CGFloat(fine.x * 2 + sz) - CGFloat(ex * 2 + s0)) / 2 / sx)
            sizes.append(CGFloat(sz) / CGFloat(max(1, s0)))

            // The badge, if the Dock shows one: the red blob at the icon's top corner (top right; top left in
            // a right-to-left system). Only the one blob touching that corner counts, found by growing from the
            // red pixel nearest to it: a red neighbour icon (Music, say) is never taken for part of it.
            var badgeBox: CGRect?
            if let b = t.badge, !b.isEmpty {
                let lead = systemIsRTL
                let x0 = max(0, lead ? fine.x - sz * 20 / 100 : fine.x + sz * 45 / 100)
                let x1 = min(img.w - 1, lead ? fine.x + sz * 55 / 100 : fine.x + sz * 120 / 100)
                let y0 = max(0, fine.y - sz * 20 / 100), y1 = min(img.h - 1, fine.y + sz * 55 / 100)
                func isRed(_ x: Int, _ y: Int) -> Bool {
                    let k = (y * img.w + x) * 4
                    let R = Int(img.data[k]), G = Int(img.data[k + 1]), B = Int(img.data[k + 2]), A = Int(img.data[k + 3])
                    guard A > 200, R > 160, R - max(G, B) > 70 else { return false }
                    // over the icon itself, only where the icon isn't red of its own
                    let ix = x - fine.x, iy = y - fine.y
                    if ix >= 0, iy >= 0, ix < sz, iy < sz, fine.tpl.alpha(ix, iy) > 30 {
                        let q = (iy * sz + ix) * 4
                        let r2 = Int(fine.tpl.data[q]), g2 = Int(fine.tpl.data[q + 1]), b2 = Int(fine.tpl.data[q + 2])
                        if r2 > 150 && r2 - max(g2, b2) > 60 { return false }
                    }
                    return true
                }
                if x0 < x1, y0 < y1 {
                    // the seed: the red pixel nearest the corner
                    let cxn = lead ? fine.x + sz * 12 / 100 : fine.x + sz * 88 / 100, cyn = fine.y + sz * 12 / 100
                    var seed: (x: Int, y: Int)?
                    var bestD = Int.max
                    for y in y0...y1 { for x in x0...x1 where isRed(x, y) {
                        let d = (x - cxn) * (x - cxn) + (y - cyn) * (y - cyn)
                        if d < bestD { bestD = d; seed = (x, y) }
                    } }
                    if let sd = seed, bestD <= (sz * 30 / 100) * (sz * 30 / 100) {
                        let rw = x1 - x0 + 1
                        var seen = [Bool](repeating: false, count: rw * (y1 - y0 + 1))
                        var stack = [sd]
                        seen[(sd.y - y0) * rw + (sd.x - x0)] = true
                        var minX = sd.x, maxX = sd.x, minY = sd.y, maxY = sd.y, count = 0
                        while let p = stack.popLast() {
                            count += 1
                            minX = min(minX, p.x); maxX = max(maxX, p.x); minY = min(minY, p.y); maxY = max(maxY, p.y)
                            for (nx, ny) in [(p.x + 1, p.y), (p.x - 1, p.y), (p.x, p.y + 1), (p.x, p.y - 1)] {
                                guard nx >= x0, nx <= x1, ny >= y0, ny <= y1 else { continue }
                                let i = (ny - y0) * rw + (nx - x0)
                                if !seen[i] && isRed(nx, ny) { seen[i] = true; stack.append((nx, ny)) }
                            }
                        }
                        let bh = maxY - minY + 1
                        // a badge: big enough to be one, and never bigger than half the icon
                        if count > 20, bh > sz / 8, bh < sz / 2 {
                            let box = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: bh)
                            badgeBox = box
                            let s = CGFloat(sz)
                            let fromLead = lead ? (CGFloat(fine.x) + s - box.midX) / s : (box.midX - CGFloat(fine.x)) / s
                            badges.append((fromLead, (box.midY - CGFloat(fine.y)) / s, box.height / s))
                        }
                    }
                }
            }

            let px = CGRect(x: fine.x, y: fine.y, width: sz, height: sz)
            guard let crop = image.cropping(to: px) else { continue }
            let w = crop.width, h = crop.height
            let full = CGRect(x: 0, y: 0, width: w, height: h)
            var proposed = full
            guard let shape = icon.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else { continue }
            func context() -> CGContext? {
                CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            }
            // 1. the real pixels, a pixel inside the outline, without the badge. (Clipped first: drawing
            // the outline into a smaller rect only masks inside that rect, and would leave a square frame
            // of the picture around the icon.)
            guard let rc = context() else { continue }
            rc.clip(to: full.insetBy(dx: 1, dy: 1))
            rc.draw(crop, in: full)
            rc.setBlendMode(.destinationIn)
            rc.draw(shape, in: full.insetBy(dx: 1, dy: 1))
            if let bb = badgeBox {
                let local = CGRect(x: bb.minX - CGFloat(fine.x), y: CGFloat(h) - (bb.maxY - CGFloat(fine.y)),
                                   width: bb.width, height: bb.height).insetBy(dx: -2.5, dy: -2.5)
                rc.setBlendMode(.clear)
                rc.addPath(CGPath(roundedRect: local, cornerWidth: local.height / 2, cornerHeight: local.height / 2, transform: nil))
                rc.fillPath()
            }
            guard let realPart = rc.makeImage() else { continue }
            // 2. the app's own icon under them: the clean edge, and clean where the badge was
            guard let oc = context() else { continue }
            oc.draw(shape, in: full)
            oc.draw(realPart, in: full)
            guard let cut = oc.makeImage() else { continue }
            t.shadow = makeShadow(from: icon)          // the shadow keeps the clean outline
            t.icon = NSImage(cgImage: cut, size: r.size)
        }
        if !badges.isEmpty {
            func med(_ a: [CGFloat]) -> CGFloat { a.sorted()[a.count / 2] }
            Geometry.badge = (med(badges.map { $0.x }), med(badges.map { $0.y }), med(badges.map { $0.d }))
        }
        guard offsets.count >= 3 else { return nil }          // too few to tell
        func med(_ a: [CGFloat]) -> CGFloat { a.sorted()[a.count / 2] }
        return Found(dx: med(dxs), dy: med(offsets), size: med(sizes))
    }
}

// MARK: - Replica controller

final class ReplicaController {
    private enum Phase { case off, preparing, entering, active, landing, leaving }
    private enum Handoff { case crossfade, slide, linger }
    // crossfade: into the real Dock underneath. slide: down, like an auto-hide Dock.
    // linger: an auto-hide Dock with the pointer still on it stays up (as the real one would), working as
    // the Dock, until the pointer leaves; then it slides down.

    private var phase: Phase = .off
    private var handoff: Handoff = .slide
    private var phaseStart: Double = 0
    private var lastFrame: Double = 0
    private var introStart: Double = 0
    private var realDockHandled = false
    private var coverMode = false               // a picture of the background hides the real Dock under the replica
    private var startedWithAutohide = false     // the user's Dock hides itself: we never change that setting
    private var exitToReal = false              // on exit the real Dock is (or stays) up underneath: reveal it
    private let audioWork = DispatchQueue(label: "docktave.audio-setup", qos: .userInitiated)
    private var passThrough = false             // the real Dock stays live under the replica and takes the mouse
    private var realDockShowing = false
    private var lingerAway: Double = 0
    /// The replica is being used as the Dock: while dancing, and while lingering after the dance.
    private var worksAsDock: Bool { phase == .active || (phase == .leaving && handoff == .linger) }
    private var lastPlacement: Double = 0
    private var pointerWatch: Timer?

    private var window: NSPanel?
    private var glass: NSGlassEffectView?
    private var backdrop: NSView?             // the frosted picture behind the glass
    private var strip: NSView?                // the sharp picture below the glass (only while needed)
    private var stripHoldUntil: Double = 0
    private var backdropRegion = CGRect.zero
    private var backdropBusy = false

    private var lastBackdrop: Double = 0
    private var waveOriginX: CGFloat = 0
    private var realDockPicture: CGImage?
    private var photo: NSView?                  // the real Dock's own picture (lingering after the dance)
    private var photoRegion = CGRect.zero
    private var pictureRegion = CGRect.zero
    private var photoFadeStart: Double?
    private var startGlassWidth: CGFloat = 0
    private var startTileCount = 0
    private var fadeStart: Double?
    private var wipe: WipeMask?
    private weak var wipeTarget: NSView?
    private var wipeLine: CGFloat = .greatestFiniteMagnitude
    private var aura: (NSView & SoundCloud)?
    private let icons = IconsView()
    private let labels = NameLabelView()
    private let volumeBar = VolumeBar(frame: NSRect(x: 0, y: 0, width: VolumeBar.capsuleWidth + 8 + VolumeBar.height, height: VolumeBar.height))
    private var link: CADisplayLink?
    private var screen: NSScreen?

    // layout
    private var tiles: [DockTile] = []
    private var cellY: CGFloat = 0
    private var cellH: CGFloat = 89
    private var glassRect = NSRect.zero          // as drawn (glides toward glassTarget)
    private var glassTarget = NSRect.zero
    private var hideDistance: CGFloat = 140
    private var slide: CGFloat = 0
    private var presence: CGFloat = 0           // the cloud, 0...1
    private var lastDrawnTop: CGFloat = 0
    private var seedCounter = 0
    private var trashFull = false

    // live Dock
    private var pollTimer: Timer?
    private var polling = false
    private let probeQueue = DispatchQueue(label: "docktave.dock", qos: .userInitiated)
    private var workspaceObservers: [NSObjectProtocol] = []

    // physics + audio
    private var history: [BeatEvent] = []
    private var pending: [CGFloat] = [0, 0, 0, 0]
    private var accumulator: Double = 0
    private var audioAge: Double = 0
    private var pull: CGFloat = 0
    private var groove = GrooveLock()
    private var exitStart: Double = 0
    private var exitLid: CGFloat = 0
    private var exitAccumulator: Double = 0
    private var entryTime: Double = 0
    private var levelFast: CGFloat = 0
    private var levelSlow: CGFloat = 0.1
    private var syncSeconds: Double = 0
    private let audio = SystemAudioTap()
    // Playing on the Dock: the number keys are piano keys while the pointer is on the Dock.
    private let piano = Piano()
    private let keys = KeyCatcher()
    private let mouse = MouseCatcher()

    /// Docktave's menu opened or closed. While it is open, clicks and swipes on our Dock still reach it.
    func setMenuOpen(_ open: Bool) {
        guard open, phase != .off, phase != .preparing, !passThrough else { mouse.stop(); return }
        mouse.isOver = { [weak self] p in self?.overDock(p) ?? false }
        mouse.onDown = { [weak self] p in
            guard let self = self, let w = self.window else { return }
            self.press(at: w.convertPoint(fromScreen: p))
        }
        mouse.onUp = { [weak self] p in
            guard let self = self, let w = self.window else { return }
            self.release(at: w.convertPoint(fromScreen: p))
        }
        mouse.onScroll = { [weak self] e in self?.scroll(e, onReplica: true) }
        mouse.start()
    }

    /// Our Dock (its glass or an icon) under this point, Cocoa screen coordinates.
    private func overDock(_ p: NSPoint) -> Bool {
        guard phase != .off, phase != .preparing, !passThrough, let w = window else { return false }
        let wp = w.convertPoint(fromScreen: p)
        return tile(at: wp) != nil || glassRect.offsetBy(dx: 0, dy: -slide).insetBy(dx: -12, dy: -4).contains(wp)
    }
    private var keyNotes = KeyFinder.notes(tonic: 0, minor: false)   // C major pentatonic until the song's key is known
    private var soundingNote: [Int: (note: UInt8, sound: Sound)] = [:]
    /// cell: the loop (0…9) a note is recorded into or played by; −1: just played.
    private var keyHits: [(at: Double, key: Int, down: Bool, cell: Int)] = []
    private var heldKeys: [Int: Double] = [:]        // keys held (as seen: after the output delay) → since
    private var lastKeyLook: Double = 0
    private var keyKnown = false
    private var candidateKey: (tonic: Int, minor: Bool)?

    // The looper: ten loops (R held and a number records into that one; R alone ends the recording and the
    // loop plays, with the others). Each note keeps the sound it was played with. Only for this session.
    private struct LoopHit { var t: Double; var key: Int; var down: Bool; var sound: Sound }
    private final class LoopCell {
        var hits: [LoopHit] = []
        var length: Double = 0                       // 0: empty
        var anchor: Double = 0                       // a moment its round began
        var cursor: Double = 0
        var notes: [Int: (note: UInt8, sound: Sound)] = [:]      // sounding now, by key
    }
    private let cells: [LoopCell] = (0..<10).map { _ in LoopCell() }
    private var recordingCell: Int?
    private var recording: Bool { recordingCell != nil }
    private var recordStart: Double = 0              // when R + number was pressed
    private var recordOrigin: Double = 0             // what the recorded times count from (see startRecording)
    private var recorded: [LoopHit] = []
    /// The first loop's length is the beat of them all: later loops last a whole number of it, and go round
    /// in step with it (else layers drift apart).
    private var baseLength: Double = 0
    private var baseEpoch: Double = 0
    private var demoToken = 0
    /// The loops' colours: the first is red (as recording always was), then round the wheel.
    static let cellColors: [(CGFloat, CGFloat, CGFloat)] = {
        var out: [(CGFloat, CGFloat, CGFloat)] = [(1.0, 0.2, 0.16)]
        for hue in [32.0, 54, 110, 160, 190, 218, 262, 298, 330] as [CGFloat] {
            let c = NSColor(hue: hue / 360, saturation: 0.8, brightness: 1, alpha: 1).usingColorSpace(.sRGB) ?? .white
            out.append((c.redComponent, c.greenComponent, c.blueComponent))
        }
        return out
    }()
    // the volume keys, held: the volume keeps moving smoothly (not in steps)
    private var volumeHold = 0
    private var volumeHoldSince: Double = 0
    private let queue = EventQueue()

    // pointer and gestures
    private var pressedTile: DockTile?
    private var gestureSum: CGFloat = 0
    private var gestureDone = false
    private var gestureOnRealDock = false
    private var gestureOnIcon = false
    private var restartPending = false
    private var sizeChange: (cell: CGFloat, items: Int, since: Double, reads: Int)?          // the Dock changed size: start again once off
    /// The menu-bar icon's place on the screen (Cocoa coordinates): the same two-finger swipe works there too.
    var iconFrame: (() -> NSRect?)?
    private func pointerOnIcon() -> Bool {
        guard let f = iconFrame?() else { return false }
        return f.insetBy(dx: -3, dy: -3).contains(NSEvent.mouseLocation)
    }
    private var monitors: [Any] = []
    var onStateChange: (() -> Void)?
    /// What the menu-bar icon's liquid moves with: overall loudness and the kick, 0…1 (while active).
    private(set) var meterLevel: CGFloat = 0
    private(set) var meterEnv: [CGFloat] = [0, 0, 0, 0]   // kick, bass, snare, hats
    private(set) var meterSpec: [CGFloat] = []              // low … high, 0…1 (the cloud's spectrum)
    private var meterTaps: [CGFloat] = []                   // piano keys struck since the icon last asked (0…1 across)
    /// What the menu-bar icon's liquid lives with, taken once a frame (the struck keys are handed over once).
    func takeMeter() -> MeterFrame {
        defer { meterTaps.removeAll() }
        let held = heldKeys.keys.map { CGFloat($0) / 9 }
        return MeterFrame(level: meterLevel, env: meterEnv, spec: meterSpec, taps: meterTaps, held: held)
    }
    /// delete (on the Dock) pauses the listening to the computer's sound; for this session of the mode only.
    private var listening = true

    var isOn: Bool { phase == .preparing || phase == .entering || phase == .active }
    var isLingering: Bool { phase == .leaving && handoff == .linger }
    func audioSummary() -> String { audio.summary() }

    // MARK: gestures

    /// Two fingers up on the real Dock: start. Two fingers down on the replica: stop.
    func installGestures() {
        guard monitors.isEmpty else { return }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] e in
            self?.scroll(e, onReplica: false)
        }) { monitors.append(g) }
        if let c = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: { [weak self] _ in
            if self?.passThrough == true { self?.clicked(at: NSEvent.mouseLocation) }
        }) { monitors.append(c) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] e in
            self?.scroll(e, onReplica: true)
            return e
        }) { monitors.append(l) }
    }

    /// Is the pointer on the real, visible Dock? (screen coordinates, origin top-left)
    private func pointerOnRealDock(_ e: NSEvent) -> Bool {
        guard let scr = NSScreen.screens.first, let loc = e.cgEvent?.location,
              let layout = DockLayout.read(screenHeight: scr.frame.height),
              layout.realVisible, let f = layout.realFrame else { return false }
        return f.insetBy(dx: -4, dy: -12).contains(loc)
    }

    private func scroll(_ e: NSEvent, onReplica: Bool) {
        guard e.hasPreciseScrollingDeltas else { return }      // trackpad (and Magic Mouse) only
        if e.phase.contains(.began) {
            gestureSum = 0
            gestureDone = false
            gestureOnRealDock = phase == .off && !onReplica && pointerOnRealDock(e)
            gestureOnIcon = pointerOnIcon()
        }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { gestureSum = 0; return }
        guard e.momentumPhase.isEmpty, !gestureDone, abs(e.scrollingDeltaY) >= abs(e.scrollingDeltaX) else { return }
        // Physical finger direction, whatever the "natural scrolling" setting is: + = fingers move up.
        let finger = e.isDirectionInvertedFromDevice ? -e.scrollingDeltaY : e.scrollingDeltaY
        gestureSum += finger
        if phase == .off && (gestureOnRealDock || gestureOnIcon) && gestureSum > Gesture.threshold {
            gestureDone = true
            if ensureAccessibility() { start() }
            onStateChange?()
        } else if phase == .leaving && handoff == .linger && onReplica && gestureSum > Gesture.threshold {
            gestureDone = true                       // still up after the dance: swipe up to dance again
            resume()
            onStateChange?()
        } else if phase == .active && (onReplica || gestureOnIcon || pointerOnDock()) && gestureSum < -Gesture.threshold {
            gestureDone = true
            stop()
            onStateChange?()
        }
    }

    // MARK: start / stop

    func start() {
        pointerWatch?.invalidate()
        pointerWatch = nil
        Trace.begin("start")
        guard phase == .off, let scr = NSScreen.screens.first,
              let first = DockLayout.read(screenHeight: scr.frame.height) else { return }
        // The Dock may have another size than at the last measurement: fit (and measure again if so).
        Geometry.fit(cell: first.cellH)
        Trace.step("Dock read")
        // A Dock that was just called up by the pointer is still sliding into place. Measure and photograph
        // it only once it has stopped (otherwise the replica sits at the wrong height and the real icons are
        // cut from a moving picture).
        phase = .preparing
        onStateChange?()
        waitForSteadyDock(scr, previous: nil, attempts: 0) { [weak self] layout in
            guard let self = self, self.phase == .preparing else { return }
            self.phase = .off
            Trace.step("Dock steady")
            self.begin(scr, layout)
        }
    }

    private func waitForSteadyDock(_ scr: NSScreen, previous: DockLayout?, attempts: Int, done: @escaping (DockLayout) -> Void) {
        guard let now = DockLayout.read(screenHeight: scr.frame.height) else {
            if let p = previous { done(p) } else { phase = .off; onStateChange?() }
            return
        }
        if let p = previous, abs(p.cellY - now.cellY) < 0.5, abs(p.glass.width - now.glass.width) < 0.5,
           abs(p.glass.minX - now.glass.minX) < 0.5 {
            // An auto-hide Dock reports its final place before its slide has finished on screen.
            if RealDock.autohide {
                // (A short wait: a picture taken while it still moves is noticed later, and not used.)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { done(now) }
            } else {
                done(now)
            }
            return
        }
        if attempts >= 12 { done(now); return }                     // ~0.7 s at most
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.waitForSteadyDock(scr, previous: now, attempts: attempts + 1, done: done)
        }
    }

    private func begin(_ scr: NSScreen, _ layout: DockLayout) {
        screen = scr
        let m = NSEvent.mouseLocation
        waveOriginX = layout.glass.insetBy(dx: -40, dy: -40).contains(m) ? m.x - scr.frame.minX : layout.glass.midX

        // The area the backdrop must cover: exactly the real Dock's glass (2 pt more), nothing beside it.
        backdropRegion = ReplicaController.region(for: layout.glass, screen: scr)
        phase = .preparing
        onStateChange?()
        // Open the sound now: setting up the tap takes a moment, better spent while the pictures are taken
        // than at the start of the entry animation. (Its events are only used once the dance begins.)
        audio.onEvent = nil
        // (The piano's sound engine starts with the first key played, not here: until then the sound path
        // is exactly the plain one, as before there was a piano.)
        audio.excludeSelf = false
        let tap = audio
        audioWork.async { _ = tap.start() }      // (creating the tap can take a while: not on the main thread)
        let proceed = { [weak self] in
            guard let self0 = self else { return }
            // Where to take the pictures: from the Dock as read now, after a first measurement (if there was
            // one): a just resized Dock would otherwise be pictured where the old estimates put it.
            let now = DockLayout.read(screenHeight: scr.frame.height) ?? layout
            self0.backdropRegion = ReplicaController.region(for: now.glass, screen: scr)
            let region = self0.backdropRegion
            // Two pictures at once: behind the Dock (without it), and the Dock itself (for its real icons).
            var behind: CGImage?, withDock: CGImage?, pending = 2
            let done = {
                pending -= 1
                Trace.step("picture \(2 - pending) taken")
                guard pending == 0, let self = self, self.phase == .preparing else { return }
                self.phase = .off
                // Read again: the capture (and a first measurement) took a moment.
                let fresh = DockLayout.read(screenHeight: scr.frame.height) ?? now
                self.realDockPicture = fresh.realVisible ? withDock : nil
                self.pictureRegion = region                        // where both pictures were taken
                self.present(scr, fresh, backdrop: behind)
            }
            Backdrop.capture(region: region, screenHeight: scr.frame.height, scale: scr.backingScaleFactor) { image in
                behind = image; done()
            }
            Backdrop.capture(region: region, screenHeight: scr.frame.height, scale: scr.backingScaleFactor, keepDock: true) { image in
                withDock = image; done()
            }
        }
        if layout.realVisible && !Geometry.measured {
            Trace.step("first measurement…")
            Calibrator.run(apply: true) { Trace.step("measured"); proceed() }                // the very first time: measure, then show
        } else {
            proceed()
            if layout.realVisible { Calibrator.run(apply: false) {} } // keep the measurement fresh for next time
        }
    }

    private func present(_ scr: NSScreen, _ layout: DockLayout, backdrop image: CGImage?) {

        // A non-activating panel: clicking the replica opens apps without bringing Docktave forward.
        let w = NSPanel(contentRect: scr.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.hidesOnDeactivate = false
        w.becomesKeyOnlyIfNeeded = true
        // Just above the Dock; below menus, so an icon's right-click menu still shows on top.
        w.isFloatingPanel = true                  // (sets a level of its own: the real one is set right after)
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        // Every Space, including other apps' full-screen Spaces (canJoinAllApplications + fullScreenAuxiliary).
        w.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        w.isReleasedWhenClosed = false

        let root = DockRootView(frame: NSRect(origin: .zero, size: scr.frame.size))
        root.wantsLayer = true
        root.onPress = { [weak self] p in self?.press(at: p) }
        root.onRelease = { [weak self] p in self?.release(at: p) }
        root.onMenu = { [weak self] p in self?.menu(at: p) }

        // Under everything: the picture of what is behind the Dock (hides the real Dock as it moves).
        let back = NSView(frame: backdropRegion)
        back.wantsLayer = true
        back.layer?.contentsGravity = .resize
        back.layer?.cornerRadius = Geometry.glassRadius + 1      // shaped like the glass at the top
        back.layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        back.layer?.cornerCurve = .continuous
        back.layer?.masksToBounds = true
        back.isHidden = image == nil
        // Below the glass's bottom edge the screen stays see-through: there the picture is sharp (not frosted)
        // and is shown only while a hiding real Dock may still be passing through it.
        let under = NSView(frame: .zero)
        under.wantsLayer = true
        under.layer?.contentsGravity = .resize
        under.isHidden = image == nil
        root.addSubview(under)
        root.addSubview(back)
        backdrop = back
        strip = under
        if let image = image { showBackdrop(image, region: backdropRegion, glass: layout.glass, scale: scr.backingScaleFactor) }

        let g = NSGlassEffectView(frame: layout.glass)
        g.cornerRadius = Geometry.glassRadius
        GlassMaterial.makeDockGlass(g)            // the Dock's own material
        root.addSubview(g)

        // The liquid sits on the glass, under the icons.
        let scale = scr.backingScaleFactor
        let cloud: NSView & SoundCloud
        if let m = FluidView(frame: layout.glass, scale: scale) { cloud = m } else { cloud = QuietCloud(frame: layout.glass) }
        root.addSubview(cloud)

        icons.frame = root.bounds
        icons.iconSize = Geometry.iconSize ?? CGFloat((UserDefaults(suiteName: "com.apple.dock")?.object(forKey: "tilesize") as? NSNumber)?.doubleValue ?? 64)
        // The real Dock's own picture, shown instead of the replica while it lingers after the dance.
        let ph = NSView(frame: pictureRegion)
        ph.wantsLayer = true
        ph.layer?.contents = realDockPicture
        ph.layer?.contentsGravity = .resize
        ph.alphaValue = 0
        photo = realDockPicture != nil ? ph : nil
        photoRegion = pictureRegion
        photoFadeStart = nil
        // The name label sits behind the icons (a jumping icon passes in front of it), like the Dock's own.
        labels.frame = root.bounds
        labels.iconSize = icons.iconSize
        labels.iconAlpha = 0
        volumeBar.isHidden = true
        root.addSubview(volumeBar)               // behind the icons: a jumping icon passes in front of it
        root.addSubview(labels)
        root.addSubview(icons)
        root.addSubview(ph)              // above the icons: it fades in over them, never half see-through
        w.contentView = root

        tiles = []
        seedCounter = 0
        trashFull = DockProbe.trashIsFull()
        cellY = layout.cellY
        cellH = layout.cellH
        glassTarget = layout.glass
        glassRect = layout.glass
        merge(layout, animated: false)
        // Wear the real Dock's own icons (not with magnification on: the picture could be magnified).
        let magnifies = UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "magnification") ?? false
        if let pic = realDockPicture, !magnifies {
            icons.slide = 0
            icons.offset = .zero
            let found = RealIcons.apply(pic, region: pictureRegion, tiles: tiles) { self.icons.restRect($0) }
            // A Dock that stays put can't have been moving in the picture: any steady difference is ours to
            // correct (a just resized Dock can be several points off). One that hides itself may have been.
            let moving: CGFloat = RealDock.autohide ? 3 : 10
            if let f = found, abs(f.dy) > moving || abs(f.dx) > 10 { photo = nil }   // the Dock was moving in the picture
            else if let f = found {
                // The icons sat a little off from where the replica draws them: correct the placement (and
                // keep it), so the replica lines up with the real Dock exactly, from now on.
                Geometry.correct(dx: f.dx, dy: f.dy, size: f.size, current: icons.iconSize, cell: cellH)
                if let s = Geometry.iconSize { icons.iconSize = s }
                icons.render()
            }
        }
        realDockPicture = nil
        // (The real Dock's picture is no longer shown at the end: it would carry the background as it was
        // when the mode started. The replica's own glass, over the live screen, takes its place.)
        photo = nil
        startGlassWidth = layout.glass.width
        startTileCount = tiles.count
        icons.iconAlpha = 1
        fadeStart = nil

        history.removeAll()
        pending = [0, 0, 0, 0]
        accumulator = 0
        audioAge = 0
        groove = GrooveLock()
        pull = 0
        presence = 0
        lastDrawnTop = 0
        pressedTile = nil
        realDockHandled = false
        _ = queue.drain()

        window = w
        glass = g
        backdrop = back
        lastBackdrop = CACurrentMediaTime()
        aura = cloud
        hideDistance = layout.glass.maxY + 24

        // Two ways to run, and the user's Dock settings are never touched in either:
        // - An always-visible Dock (with the background picture): the real Dock stays on screen, live, under
        //   the replica. It shows the app names, takes the clicks, opens menus and stacks; the replica lets the
        //   mouse through and only covers it visually.
        // - A Dock that hides itself: it hides as it always does (under the replica, unseen). The replica is then
        //   a working Dock of its own: names, clicks and menus; and on exit it slides down like the Dock would.
        //   (Changing the auto-hide setting made macOS resize full-size windows and could leave the Dock stuck.)
        coverMode = image != nil
        startedWithAutohide = RealDock.autohide
        passThrough = coverMode && !startedWithAutohide
        realDockShowing = layout.realVisible
        stripHoldUntil = startedWithAutohide ? CACurrentMediaTime() + 1.2 : 0
        strip?.alphaValue = startedWithAutohide ? 1 : 0
        if !passThrough && !DockGuard.start() {
            NSLog("Docktave: could not guard the bottom edge")
        }
        handoff = layout.realVisible ? .crossfade : .slide
        cloud.sweep(up: true)                     // the liquid rises with the swipe
        if handoff == .crossfade {
            slide = 0
            w.alphaValue = 0
        } else {
            slide = hideDistance
            w.alphaValue = 1
        }
        applyLayout()
        w.orderFrontRegardless()
        placeAboveDock()
        Trace.step("window shown")
        entryTime = CACurrentMediaTime()
        phase = .entering
        let now = CACurrentMediaTime()
        phaseStart = now
        introStart = now
        lastFrame = now
        let l = icons.displayLink(target: self, selector: #selector(frame(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        startWatchingDock()
    }

    private func stopAudio() {
        let tap = audio
        audioWork.sync { tap.stop() }
    }

    /// Turn off: the icons land, then the real Dock comes back (or the replica slides away).
    func stop() {
        guard isOn else { return }
        if phase == .preparing { stopAudio(); phase = .off; onStateChange?(); return }
        stopAudio()
        aura?.sweep(up: false)                    // the curtain of light sweeps down through the liquid
        exitStart = CACurrentMediaTime()
        exitAccumulator = 0
        exitLid = (tiles.map { $0.y }.max() ?? 0) + 30
        phase = .landing
        phaseStart = CACurrentMediaTime()
        // An auto-hide Dock that never went down (the pointer stayed on it the whole time) is still up under
        // the replica. Then hand over to it, as with an always-shown Dock: from here on it is the real Dock
        // that hides when the pointer goes up, with its own timing, and nothing can lag behind it.
        exitToReal = passThrough
        if !exitToReal, startedWithAutohide, let scr = screen,
           let now = DockLayout.read(screenHeight: scr.frame.height), now.realVisible {
            exitToReal = true
            realDockShowing = true
        }
        startWipe()
    }

    // MARK: the hand-over, hidden in the liquid's exit

    /// The real Dock is revealed by the same curtain of light that drains the liquid, from the top down:
    /// - always-visible Dock: the replica is wiped away above the curtain (the live real Dock is underneath);
    /// - auto-hide Dock with the pointer still on it: the real Dock's own picture is wiped in above the curtain.
    /// The edge never passes an icon still in the air: it waits above it until it has come down.
    private func startWipe() {
        endWipe()
        wipeLine = .greatestFiniteMagnitude
        let unchanged = tiles.count == startTileCount && abs(glassRect.width - startGlassWidth) < 1
        if exitToReal, let root = window?.contentView, let layer = root.layer {
            let m = WipeMask(keepAbove: false)
            layer.mask = m.layer
            wipe = m
            wipeTarget = root
        } else if startedWithAutohide, pointerOnDock(), unchanged, let ph = photo, let layer = ph.layer {
            let m = WipeMask(keepAbove: true)
            layer.mask = m.layer
            ph.alphaValue = 1
            photoFadeStart = 0                     // (shown: the linger needs no fade of its own)
            wipe = m
            wipeTarget = ph
        } else {
            return
        }
        _ = updateWipe(now: CACurrentMediaTime(), dt: 0)
    }

    /// Moves the edge; true once it has passed the whole Dock.
    private func updateWipe(now: Double, dt: Double) -> Bool {
        guard let m = wipe, let target = wipeTarget else { return true }
        // The shader's curtain (in glass heights, 0 = bottom of the glass), and a little above it, so the
        // band of light itself stays visible and the seam sits inside it.
        let p = (now - exitStart) / FluidView.exitSeconds
        let ep = CGFloat(min(1, max(0, p)))
        let e = ep * ep * (3 - 2 * ep)
        let front = 1.35 + (-0.4 - 1.35) * e
        var curtain = glassRect.minY + glassRect.height * (front + 0.18)
        if p > 1 { curtain -= CGFloat(p - 1) * 300 }
        // Never through an icon in the air.
        var airTop = -CGFloat.greatestFiniteMagnitude
        for t in tiles where !t.isSeparator && t.y > 1 { airTop = max(airTop, icons.iconRect(t).maxY) }
        let wanted = max(curtain, airTop + 8)
        let fastest = CGFloat(max(dt, 1.0 / 120)) * 700          // pt per frame at most, going down
        wipeLine = wipeLine > 1e8 ? wanted : max(min(wipeLine, wanted), wipeLine - fastest)
        let f = Metrics.wipeFeather
        m.set(y: wipeLine - target.frame.minY, feather: f, size: target.bounds.size,
              keepFrom: glassRect.maxY + f - target.frame.minY)
        return wipeLine < glassRect.minY - 2 * f
    }

    private func endWipe() {
        wipeTarget?.layer?.mask = nil
        wipe = nil
        wipeTarget = nil
    }

    func forceStop() {
        stopAudio()
        teardown()
        pointerWatch?.invalidate()
        pointerWatch = nil
        RealDock.restore()
    }

    /// Is the pointer on the Dock (or below it, at the screen edge)?
    private func pointerOnDock() -> Bool {
        guard let scr = screen else { return false }
        let m = NSEvent.mouseLocation
        let p = NSPoint(x: m.x - scr.frame.minX, y: m.y - scr.frame.minY)
        let area = NSRect(x: glassRect.minX - 12, y: -2, width: glassRect.width + 24, height: glassRect.maxY + 14)
        return area.contains(p)
    }

    /// After a handoff to an auto-hide Dock that we showed for the pointer: put auto-hide back once the
    /// pointer leaves, so the Dock then hides by itself exactly as it normally would.
    private func restoreWhenPointerLeaves() {
        pointerWatch?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            if !self.pointerOnDock() {
                timer.invalidate()
                self.pointerWatch = nil
                RealDock.restore()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        pointerWatch = t
    }

    private var frameCount = 0, slowFrames = 0
    private var frameTime: Double = 0

    private func teardown() {
        if frameCount > 60 {
            Trace.note(String(format: "dance: %.0f s, %.1f frames a second, %d slow frames (%.1f%%)", frameTime,
                              Double(frameCount) / max(0.001, frameTime), slowFrames, 100 * Double(slowFrames) / Double(frameCount)))
        }
        frameCount = 0; slowFrames = 0; frameTime = 0
        keys.stop()
        mouse.stop()
        volumeHold = 0
        heldKeys.removeAll()
        stopLoop()
        demoToken += 1
        for n in soundingNote.values { piano.noteOff(n.note, sound: n.sound) }
        piano.stop()
        for t in tiles { t.hold = 0 }
        soundingNote.removeAll()
        keyHits.removeAll()
        link?.invalidate()
        link = nil
        stopWatchingDock()
        stopAudio()
        DockGuard.stop()
        if RealDock.changed {
            if !RealDock.original { RealDock.restore() }       // an always-visible Dock: it is already back
            else { restoreWhenPointerLeaves() }                // auto-hide: it hides once the pointer leaves it
        }
        endWipe()
        window?.orderOut(nil)
        window = nil
        glass = nil
        backdrop = nil
        strip = nil
        photo = nil
        aura = nil
        tiles = []
        icons.tiles = []
        icons.hovered = nil
        labels.tiles = []
        labels.hovered = nil
        phase = .off
        onStateChange?()
        if restartPending {
            restartPending = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, self.phase == .off else { return }
                self.start()
                self.onStateChange?()
            }
        }
    }

    /// From lingering straight back into the dance.
    private func resume() {
        endWipe()
        window?.alphaValue = 1
        photo?.alphaValue = 0
        photoFadeStart = nil
        icons.iconAlpha = 1
        backdrop?.alphaValue = 1
        stripHoldUntil = 0
        slide = 0
        presence = 0
        aura?.sweep(up: true)
        entryTime = CACurrentMediaTime()
        beginActive(now: entryTime)
    }

    private func beginActive(now: Double) {
        Trace.step("animation begins")
        keys.onKey = { [weak self] key, down in self?.played(key, down: down) }
        keys.onRecord = { [weak self] in self?.finishRecording() }
        keys.onRecordCell = { [weak self] cell in self?.startRecording(cell) }
        piano.soundsInUse = { [weak self] in
            guard let self = self else { return [] }
            var used = Set<Sound>()
            for c in self.cells { for h in c.hits { used.insert(h.sound) } }
            for h in self.recorded { used.insert(h.sound) }
            for n in self.soundingNote.values { used.insert(n.sound) }
            return used
        }
        listening = true
        volumeBar.resetListening()
        keys.onListen = { [weak self] in
            guard let self = self else { return }
            self.listening.toggle()
            self.volumeBar.showListening(self.listening, volume: self.piano.volume)
        }
        keys.onVolume = { [weak self] d, down in
            guard let self = self else { return }
            if !down {                                           // let go
                if self.volumeHold == d { self.volumeHold = 0; self.volumeBar.holding = false }
                return
            }
            // A press: one step (of sixteen), at once; held, it then glides on (see the frame).
            let before = self.piano.volume
            self.piano.changeVolume(d)
            self.volumeHold = d
            self.volumeHoldSince = CACurrentMediaTime()
            self.volumeBar.show(self.piano.volume, pushedPast: before == self.piano.volume ? d : 0)
            // (no sample note: the player hears the new volume on the next key they play)
        }
        // [ and ]: another kind of this instrument; O and P: another instrument. Only a wave of its colour
        // shows the change. With the backslash key held it is also heard: a note or two for a kind (sound
        // only), a little phrase on the icons for an instrument.
        keys.onSound = { [weak self] d, show in
            guard let self = self else { return }
            self.wakePiano()
            self.piano.stepKind(d)
            let c = self.piano.color
            self.aura?.colorWave(r: c.0, g: c.1, b: c.2)
            if show { self.taste() }
        }
        keys.onInstrument = { [weak self] d, show in
            guard let self = self else { return }
            self.wakePiano()
            self.piano.stepFamily(d)
            let c = self.piano.color
            self.aura?.colorWave(r: c.0, g: c.1, b: c.2)
            if show { self.playDemo(Piano.families[self.piano.current.family].demo) }
        }
        keys.shouldCatch = { [weak self] in
            guard let self = self else { return false }
            return self.phase == .active && self.pointerOnDock()
        }
        keys.start()
        slide = 0
        phase = .active
        phaseStart = now
        // Everyone starts at rest; the rising wave of the liquid ejects them into the dance as it passes.
        for t in tiles where t.jumpable {
            t.y = 0; t.vy = 0
            t.ejectAt = entryTime + Physics.ejectDelay + 0.09 * Double((t.seed * 37 + 11) % 10) / 10
        }

        syncSeconds = SystemAudioTap.outputIsBluetooth() ? 0.16 : 0
        let q = queue
        audio.onEvent = { e in q.push(e) }
        let tap = audio
        if let err = audioWork.sync(execute: { tap.start() }) {   // (normally already running by now)
            DispatchQueue.main.async { showAudioError(err) }
        }
    }

    // MARK: live Dock

    private func startWatchingDock() {
        let t = Timer(timeInterval: Metrics.pollSeconds, repeats: true) { [weak self] _ in self?.pollDock() }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
        let nc = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [NSWorkspace.didLaunchApplicationNotification,
                                          NSWorkspace.didTerminateApplicationNotification]
        for name in names {
            workspaceObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // The Dock updates itself a moment after the app does.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self?.pollDock() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self?.pollDock() }
            })
        }
        // Another Space or a full-screen app: stay visible, and take a new picture of what is behind.
        workspaceObservers.append(nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil,
                                                 queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.window?.orderFrontRegardless()
            self.placeAboveDock()
            self.lastBackdrop = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.lastBackdrop = 0 }   // after the animation
        })
    }

    private func stopWatchingDock() {
        pollTimer?.invalidate()
        pollTimer = nil
        let nc = NSWorkspace.shared.notificationCenter
        for o in workspaceObservers { nc.removeObserver(o) }
        workspaceObservers.removeAll()
    }

    private func pollDock() {
        guard phase != .off, !polling, let scr = screen else { return }
        polling = true
        let H = scr.frame.height
        probeQueue.async { [weak self] in
            let layout = DockLayout.read(screenHeight: H)
            let full = DockProbe.trashIsFull()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.polling = false
                guard self.phase != .off, let layout = layout else { return }
                if full != self.trashFull {
                    self.trashFull = full
                    for t in self.tiles where t.subrole == "AXTrashDockItem" {
                        t.icon = DockProbe.trashIcon()
                        t.shadow = t.icon.flatMap { makeShadow(from: $0) }
                    }
                }
                // The Dock changed size while dancing: dance out, then come back in at the new size
                // (measured again), so everything lines up with it.
                // Only a change that stays: an app being added or removed makes its cell grow from (or shrink
                // to) nothing for a moment, which a single read would take for a resize (the Dock then went
                // down and came back by itself). A real resize reads the same new size, again and again, with
                // the same items, for over a second.
                let now = CACurrentMediaTime()
                var resized = false
                if abs(layout.cellH - self.cellH) > 1 {
                    if let c = self.sizeChange, abs(c.cell - layout.cellH) <= 0.5, c.items == layout.items.count {
                        self.sizeChange = (c.cell, c.items, c.since, c.reads + 1)
                        resized = c.reads + 1 >= 3 && now - c.since >= 1.2
                    } else {
                        self.sizeChange = (layout.cellH, layout.items.count, now, 1)
                    }
                } else {
                    self.sizeChange = nil
                }
                if self.phase == .active, resized, !self.restartPending {
                    self.sizeChange = nil
                    Trace.note(String(format: "Dock size changed (%.1f -> %.1f): restarting", Double(self.cellH), Double(layout.cellH)))
                    self.restartPending = true
                    self.stop()
                    self.onStateChange?()
                    return
                }
                self.merge(layout, animated: true)
                self.realDockShowing = layout.realVisible
                self.placeAboveDock()
            }
        }
    }

    private static func key(for item: DockItem) -> String {
        if let p = item.path { return p }
        return item.subrole + "#" + item.title
    }

    private func loadIcon(_ item: DockItem) -> NSImage? {
        if let p = item.path { return NSWorkspace.shared.icon(forFile: p) }
        if item.subrole == "AXTrashDockItem" { return DockProbe.trashIcon() }
        // An item with no file of its own (an app handed over from an iPhone, say): the app of that name.
        if !item.title.isEmpty, item.title != "-" {
            for dir in ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications",
                        "/Applications/Utilities", "/System/Applications/Utilities"] {
                let p = "\(dir)/\(item.title).app"
                if FileManager.default.fileExists(atPath: p) { return NSWorkspace.shared.icon(forFile: p) }
            }
        }
        return nil
    }

    /// Bring the replica in line with the real Dock: new items grow in, removed ones shrink away,
    /// the rest glide to their new places; running dots, badges and names update.
    private func merge(_ layout: DockLayout, animated: Bool) {
        // The height is taken once, at the start: later the real Dock is hidden under the replica and its
        // reported position is off screen. Only the horizontal layout follows it live.
        if !animated {
            cellY = layout.cellY
            cellH = layout.cellH
            glassRect = layout.glass
        } else if passThrough && layout.realVisible && abs(layout.cellY - cellY) > 0.5 {
            cellY = layout.cellY
            glassRect.origin.y = layout.glass.minY
            glassRect.size.height = layout.glass.height
        }
        glassTarget = NSRect(x: layout.glass.minX, y: glassRect.minY, width: layout.glass.width, height: glassRect.height)
        let screenH = screen?.frame.height ?? 1000

        var byKey: [String: DockTile] = [:]
        for t in tiles where !t.leaving { byKey[t.key] = t }
        var used: [String: Int] = [:]
        var seen = Set<String>()
        var next: [DockTile] = []
        for (item, cell) in layout.items {
            let base = ReplicaController.key(for: item)
            let n = used[base, default: 0]
            used[base] = n + 1
            let key = n == 0 ? base : base + "#\(n)"
            seen.insert(key)
            let iconTop = cell.maxY - Geometry.iconTop
            let ceiling = max(0, screenH - iconTop - Physics.topMargin)
            if let t = byKey[key] {
                t.targetX = cell.minX
                t.width = cell.width
                t.element = item.element
                t.title = item.title
                t.running = item.running == "true"
                t.badge = item.badge
                t.ceiling = ceiling
                if !animated { t.x = cell.minX }
                next.append(t)
            } else {
                let t = DockTile(key: key, item: item, cell: cell, icon: loadIcon(item), seed: seedCounter, ceiling: ceiling)
                seedCounter += 1
                t.appear = animated ? 0 : 1
                next.append(t)
            }
        }
        for t in tiles where !seen.contains(t.key) || t.leaving {
            if !t.leaving { t.leaving = true; t.pressed = false }
            next.append(t)
        }
        tiles = next
        icons.tiles = tiles
        icons.cellY = cellY
        icons.cellH = cellH
        labels.tiles = tiles
        labels.cellY = cellY
        labels.cellH = cellH
    }

    /// Glide toward the latest Dock layout.
    private func animateLayout(dt: Double) {
        let k = CGFloat(1 - exp(-dt / Metrics.layoutSeconds))
        let ka = CGFloat(1 - exp(-dt / 0.12))
        glassRect = NSRect(x: glassRect.minX + (glassTarget.minX - glassRect.minX) * k,
                           y: glassTarget.minY,
                           width: glassRect.width + (glassTarget.width - glassRect.width) * k,
                           height: glassTarget.height)
        for t in tiles {
            t.x += (t.targetX - t.x) * k
            t.appear += ((t.leaving ? 0 : 1) - t.appear) * ka
        }
        let before = tiles.count
        tiles.removeAll { $0.leaving && $0.appear < 0.02 }
        if tiles.count != before { icons.tiles = tiles; labels.tiles = tiles }
    }

    /// Place the glass, the cloud and the icons, and redraw the strip that can contain icons.
    private func applyLayout() {
        let f = glassRect.offsetBy(dx: 0, dy: -slide)
        glass?.frame = f
        photo?.frame = photoRegion.offsetBy(dx: 0, dy: -slide)
        if let a = aura { a.frame = f.insetBy(dx: -a.outset, dy: -a.outset) }
        icons.slide = slide
        labels.slide = slide
        let lift = tiles.reduce(CGFloat(0)) { max($0, $1.y) }
        let top = cellY + cellH + lift + 70                    // + room for the name label
        let width = screen?.frame.width ?? icons.bounds.width
        let height = screen?.frame.height ?? icons.bounds.height
        _ = (width, height)
        icons.render()                       // (layers: nothing is painted, only moved)
        labels.floorY = glassRect.maxY - slide
        // While the Dock slides away, its name goes with it and a little further, off the screen.
        labels.extraDrop = hideDistance > 0 ? slide / hideDistance * 60 : 0
        labels.fallDistance = hideDistance
        labels.place()
        volumeBar.frame.origin = NSPoint(x: glassRect.minX + 14, y: glassRect.maxY - slide + 10)
        // A volume key held: after a moment the volume glides on, faster the longer it is held (like iOS).
        if volumeHold != 0 {
            let held = CACurrentMediaTime() - volumeHoldSince
            if held > 0.28 {
                let rate = Float(0.35 + 0.5 * min(1, (held - 0.28) / 1.2))       // per second
                let before = piano.volume
                piano.setVolume(before + Float(volumeHold) * rate * Float(1.0 / 60))
                volumeBar.holding = true
                volumeBar.show(piano.volume, pushedPast: before == piano.volume ? volumeHold : 0)
            }
        }
        volumeBar.tick()
        lastDrawnTop = top
    }

    /// In cover mode: sit directly above the Dock bar at the Dock's own level, so the Dock's name labels
    /// (its own windows, shown above the bar) still appear on top of the replica.
    private func placeAboveDock() {
        guard let w = window else { return }
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let bar = RealDock.barWindow()
        if !RealDock.fullScreenSpaceActive() {
            if passThrough || realDockShowing, let bar = bar, bar.onScreen {
                // Right above the Dock bar, below the Dock's own name labels and menus (also while an
                // auto-hide Dock is still up under the pointer: then its labels are the ones you see).
                if w.level.rawValue != dockLevel { w.level = NSWindow.Level(rawValue: dockLevel) }
                w.order(.above, relativeTo: bar.number)
            } else {
                if w.level.rawValue != dockLevel + 1 { w.level = NSWindow.Level(rawValue: dockLevel + 1) }
                w.orderFrontRegardless()
            }
            return
        }
        // A full-screen app: macOS only shows another app's window over full-screen content at the
        // screen-saver level.
        if w.level != .screenSaver { w.level = .screenSaver }
        w.orderFrontRegardless()
    }

    /// A click on an icon's place in the Dock (the real Dock opens the app): that icon glows for a moment
    /// and hops, like the Dock's own launch bounce.
    // MARK: playing on the Dock

    /// A number key: the note sounds now; its icons jump when the note is heard (later on Bluetooth,
    /// like the music's beats).
    /// The first key of a session: start the piano's engine, and a moment later (once it has sounded, so the
    /// system knows this app's sound) open the tap again without our own sound in it.
    private func wakePiano() {
        guard !piano.ready else { return }
        piano.start()
        let tap = audio
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.phase == .active, self.piano.ready, !tap.excludeSelf else { return }
            self.audioWork.sync { tap.stop() }
            tap.excludeSelf = true
            self.audioWork.async { _ = tap.start() }
        }
    }

    /// record: false for the short phrases that show an instrument off (never part of a loop).
    private func played(_ key: Int, down: Bool, record: Bool = true) {
        guard key >= 0, key < 10 else { return }
        if down { wakePiano() }
        let now = CACurrentMediaTime()
        let cell = record ? (recordingCell ?? -1) : -1
        if down {
            if let old = soundingNote[key] { piano.noteOff(old.note, sound: old.sound) }
            let sound = piano.current
            let note = Piano.note(key: key, scale: keyNotes, sound: sound)
            if cell >= 0 { recorded.append(LoopHit(t: now - recordOrigin, key: key, down: true, sound: sound)) }
            piano.noteOn(note, sound: sound)
            soundingNote[key] = (note, sound)
            keyHits.append((at: now + syncSeconds, key: key, down: true, cell: cell))
        } else if let old = soundingNote.removeValue(forKey: key) {
            if cell >= 0 { recorded.append(LoopHit(t: now - recordOrigin, key: key, down: false, sound: old.sound)) }
            piano.noteOff(old.note, sound: old.sound)
            keyHits.append((at: now + syncSeconds, key: key, down: false, cell: cell))
        }
    }

    /// A short phrase on the keys (the icons jump with it): how a new instrument or kind sounds.
    private func playDemo(_ phrase: [(Double, Int, Double)]) {
        demoToken += 1
        let token = demoToken
        for (at, key, length) in phrase {
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
                guard let self = self, self.demoToken == token, self.phase == .active else { return }
                self.played(key, down: true, record: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + length) { [weak self] in
                    guard let self = self, self.phase == .active else { return }
                    self.played(key, down: false, record: false)
                }
            }
        }
    }

    /// How the sound just chosen sounds: a note (two drums for a kit), heard only, the icons stay as they are.
    /// (A breath after the change: a sampler that has just loaded its sound can miss a note sent at once.)
    private func taste() {
        demoToken += 1
        let token = demoToken
        let sound = piano.current
        let keys: [(Double, Int, Double)] = Piano.kind(sound).drums != nil ? [(0.07, 0, 0.1), (0.22, 1, 0.1)] : [(0.07, 4, 0.45)]
        for (at, key, length) in keys {
            let note = Piano.note(key: key, scale: keyNotes, sound: sound)
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
                guard let self = self, self.demoToken == token, self.phase == .active else { return }
                self.piano.noteOn(note, sound: sound, velocity: 84)
                DispatchQueue.main.asyncAfter(deadline: .now() + length) { [weak self] in self?.piano.noteOff(note, sound: sound) }
            }
        }
    }

    // MARK: clearing every loop (R held)

    private var resetDone = false
    private var resetLift: CGFloat = 0

    /// R held alone: the icons rise, gently, to one low line, growing brighter; held to the end, a flash, every
    /// loop is gone, and they come down. Let go before, and nothing happens.
    private func resetGesture(dt: Double) {
        let held = keys.recordHeldAlone
        if held == nil { resetDone = false }
        var p: CGFloat = 0
        if let h = held, !resetDone { p = min(1, max(0, CGFloat((h - 0.3) / 1.0))) }
        resetLift += (p - resetLift) * CGFloat(min(1, dt * (p > resetLift ? 14 : 9)))
        guard resetLift > 0.004 else { resetLift = 0; return }
        let e = resetLift * resetLift * (3 - 2 * resetLift)
        let line = min(34, cellH * 0.42)
        let pull = CGFloat(min(1, dt * 16))
        for t in tiles where t.jumpable {
            // drawn to the line, the more the longer R is held (their own dance fades out under it)
            t.y += (line - t.y) * e * pull
            t.vy *= 1 - e
            t.hold = 0
            t.flash = max(t.flash, 0.75 * e)
            t.flashColor = (1, 1, 1)
        }
        if p >= 1, !resetDone {
            resetDone = true
            stopLoop()
            aura?.setRecording(false, committed: false)
            aura?.setLooping(false)
            aura?.colorWave(r: 1, g: 1, b: 1)
            for t in tiles where t.jumpable { t.flash = 1; t.flashColor = (1, 1, 1); t.vy = 90 }
        }
    }

    // MARK: the looper

    private var anyLoop: Bool { cells.contains { $0.length > 0 } }

    /// R held and a number: record into that loop. What was in it is gone from this moment (so R + number
    /// and R again, with nothing played, clears it). The other loops go on playing.
    private func startRecording(_ index: Int) {
        guard index >= 0, index < cells.count else { return }
        if recording { finishRecording() }
        let now = CACurrentMediaTime()
        let cell = cells[index]
        release(cell, index)
        cell.hits.removeAll()
        cell.length = 0
        if !anyLoop { baseLength = 0 }
        recordingCell = index
        recordStart = now
        // With other loops playing, this one counts from the start of the round they are in, so it goes
        // round in step with them.
        // (Pressed in the last part of a round, it is the next round that is meant: the nearest start, not the
        // one behind. Otherwise the loop began with a round of silence.)
        if baseLength > 0 {
            let rounds = (now - baseEpoch) / baseLength
            let whole = rounds.rounded(.down)
            recordOrigin = baseEpoch + (rounds - whole > 0.6 ? whole + 1 : whole) * baseLength
        } else {
            recordOrigin = now
        }
        recorded.removeAll()
        let c = ReplicaController.cellColors[index]
        aura?.setLooperColor(r: c.0, g: c.1, b: c.2)
        aura?.setRecording(true)
    }

    /// R alone: the recording ends, and what was played goes round with the other loops.
    private func finishRecording() {
        guard let index = recordingCell else { return }
        let now = CACurrentMediaTime()
        recordingCell = nil
        var events = recorded
        recorded.removeAll()
        guard now - recordStart > 0.25, events.contains(where: { $0.down }) else {
            Trace.note(String(format: "loop %d: nothing kept (%.2f s, %d notes)", index + 1, now - recordStart, events.filter { $0.down }.count))
            aura?.setRecording(false, committed: false)     // nothing recorded: the glow slips away
            aura?.setLooping(anyLoop)
            return
        }
        let cell = cells[index]
        var length: Double
        if baseLength > 0 {
            // A whole number of the first loop's rounds, fitted to what was played: it begins with the round
            // of its first note (no rounds of silence before it), and lasts to the round of its last note,
            // or to the nearest round's end to where R was pressed, whichever is later.
            let downs = events.filter { $0.down }.map { $0.t }
            let lead = max(0, (((downs.min() ?? 0) + 0.1 * baseLength) / baseLength).rounded(.down))
            if lead > 0 {
                recordOrigin += lead * baseLength
                for i in events.indices { events[i].t -= lead * baseLength }
            }
            let toLastNote = ((((downs.max() ?? 0) - lead * baseLength) + 0.02) / baseLength).rounded(.up)
            let toPress = ((now - recordOrigin) / baseLength).rounded()
            length = max(1, toLastNote, toPress) * baseLength
            cell.anchor = recordOrigin
        } else {
            length = now - recordStart
            baseLength = length
            baseEpoch = now
            cell.anchor = now
        }
        // Notes still held when recording stopped end with the loop.
        var open: [Int: Sound] = [:]
        for e in events { if e.down { open[e.key] = e.sound } else { open[e.key] = nil } }
        for (k, snd) in open { events.append(LoopHit(t: length - 0.01, key: k, down: false, sound: snd)) }
        for i in events.indices { events[i].t = min(max(0, events[i].t), length - 0.005) }
        cell.hits = events.sorted { $0.t < $1.t }
        cell.length = length
        cell.cursor = now >= cell.anchor ? (now - cell.anchor).truncatingRemainder(dividingBy: length) : 0
        Trace.note(String(format: "loop %d: kept, %.2f s (%.0f rounds of %.2f), %d notes", index + 1, length,
                          length / max(0.001, baseLength), baseLength, cell.hits.filter { $0.down }.count))
        aura?.setRecording(false, committed: true)          // kept: its colour pours down into the loops' light
        aura?.setLooping(true)
    }

    private func stopLoop() {
        for (i, cell) in cells.enumerated() {
            release(cell, i)
            cell.hits.removeAll()
            cell.length = 0
        }
        recordingCell = nil
        recorded.removeAll()
        baseLength = 0
    }

    /// Plays the loops' notes as time passes (and makes their icons jump, like keys pressed).
    private func runLoop(now: Double) {
        var first = true
        for (i, cell) in cells.enumerated() where cell.length > 0 {
            // (A frame's time can be a hair earlier than the loop's start: a negative position would look
            // like the loop going round, and fire all of its notes at once.)
            guard now >= cell.anchor else { continue }
            let pos = (now - cell.anchor).truncatingRemainder(dividingBy: cell.length)
            func fire(_ a: Double, _ b: Double) {
                for e in cell.hits where e.t > a && e.t <= b { loopNote(cell, i, e) }
            }
            if pos >= cell.cursor {
                fire(cell.cursor, pos)
            } else {                                             // went round
                fire(cell.cursor, cell.length)
                release(cell, i)
                if first { aura?.loopCameRound() }               // the loops' light brightens on the beat
                fire(-1, pos)
            }
            cell.cursor = pos
            first = false
        }
    }

    /// Every note of a loop still sounding: silenced, and its icons let go (else they would float forever).
    private func release(_ cell: LoopCell, _ index: Int) {
        for (key, n) in cell.notes {
            piano.noteOff(n.note, sound: n.sound)
            keyHits.append((at: CACurrentMediaTime() + syncSeconds, key: key, down: false, cell: index))
        }
        cell.notes.removeAll()
    }

    private func loopNote(_ cell: LoopCell, _ index: Int, _ e: LoopHit) {
        if e.down {
            if let old = cell.notes[e.key] { piano.noteOff(old.note, sound: old.sound) }
            // (the note is chosen now, from the song's key as it is now: the loops follow the music)
            let note = Piano.note(key: e.key, scale: keyNotes, sound: e.sound)
            piano.noteOn(note, sound: e.sound)
            cell.notes[e.key] = (note, e.sound)
            keyHits.append((at: CACurrentMediaTime() + syncSeconds, key: e.key, down: true, cell: index))
        } else if let old = cell.notes.removeValue(forKey: e.key) {
            piano.noteOff(old.note, sound: old.sound)
            keyHits.append((at: CACurrentMediaTime() + syncSeconds, key: e.key, down: false, cell: index))
        }
    }

    /// The icons a key plays: the Dock's icons split, left to right, into ten runs (key 1 the lowest note
    /// on the left, like a piano). With fewer than ten icons, some keys share one.
    private func keyGroup(_ key: Int) -> [DockTile] {
        // Always left to right on the screen, like the number row (whatever the Dock's own order).
        let icons = tiles.filter { $0.jumpable }.sorted { $0.x < $1.x }
        let n = icons.count
        guard n > 0 else { return [] }
        if n < 10 { return [icons[min(n - 1, key * n / 10)]] }
        return Array(icons[(key * n / 10)..<((key + 1) * n / 10)])
    }

    /// A key's jump, on top of whatever the music is doing: the middle of its run highest, the rest a little
    /// lower, the neighbours on either side just stirred; a short glow; a plume in the liquid under them.
    private func applyKeyHits(now: Double) {
        let due = keyHits.filter { $0.at <= now }
        keyHits.removeAll { $0.at <= now }
        defer {
            // Safety: an icon floats only while one of its keys is really held.
            var heldTiles = Set<ObjectIdentifier>()
            for key in heldKeys.keys { for t in keyGroup(key) { heldTiles.insert(ObjectIdentifier(t)) } }
            for t in tiles where t.hold > 0 && !heldTiles.contains(ObjectIdentifier(t)) { t.hold = 0 }
        }
        let all = tiles.filter { $0.jumpable }.sorted { $0.x < $1.x }
        for hit in due {
            let group = keyGroup(hit.key)
            guard !group.isEmpty else { continue }
            if !hit.down {                                     // the key let go: they come down normally
                for t in group { t.hold = 0 }
                heldKeys.removeValue(forKey: hit.key)
                continue
            }
            heldKeys[hit.key] = now
            if meterTaps.count < 16 { meterTaps.append(CGFloat(hit.key) / 9) }
            let mid = CGFloat(group.count - 1) / 2
            for (j, t) in group.enumerated() {
                // A tap from below, like a hammer on a string: the middle of the run a little higher, each
                // icon a touch different, never more than the music's own big jumps.
                let w = 1 - 0.25 * abs(CGFloat(j) - mid) / max(1, mid)
                let vary = 0.92 + 0.16 * CGFloat((t.seed * 29 + j * 11) % 10) / 10
                let h = min(t.ceiling * 0.8, Physics.keyPeak * w * vary * t.gain)
                let gOwn = Physics.gravity * t.weight
                let kick = sqrt(2 * gOwn * h)
                if t.y <= 1 && t.vy <= 0 {
                    t.vy = kick                                    // from the Dock: a clean launch
                    t.squash = 0.14                                // pressed down a moment first
                    t.squashV = -5
                } else {
                    t.vy = max(t.vy, 0) + 0.45 * kick              // in the air: a nudge, it keeps its own arc
                }
                t.rest = 0
                t.glow = max(t.glow, 0.35)
                t.hold = 1                                         // held: it will float (see the physics)
                t.holdSince = now
                t.holdBase = h
            }
            // the neighbours, stirred
            if let first = group.first, let last = group.last,
               let a = all.firstIndex(where: { $0 === first }), let b = all.firstIndex(where: { $0 === last }) {
                for i in [a - 1, b + 1] where i >= 0 && i < all.count {
                    let t = all[i]
                    if t.y <= 1 && t.vy <= 0 { t.vy = sqrt(2 * Physics.gravity * t.weight * 14) }
                }
            }
            let xs = group.map { icons.restRect($0).midX }
            let x = ((xs.min() ?? 0) + (xs.max() ?? 0)) / 2
            let fx = (x - glassRect.minX) / max(1, glassRect.width)
            if hit.cell >= 0 {
                // a note of a loop: the liquid's plume, and a moment of light on its icons, in the loop's colour
                let c = ReplicaController.cellColors[min(hit.cell, ReplicaController.cellColors.count - 1)]
                aura?.note(at: fx, strength: 0.55, r: c.0, g: c.1, b: c.2)
                for t in group { t.flash = 1; t.flashColor = c }
            } else {
                aura?.note(at: fx, strength: 0.55, red: false)
            }
        }
    }

    /// Follow the song's key, so whatever is played on the Dock fits the music.
    private func followKey(now: Double, sound: AudioFrame) {
        guard now - lastKeyLook > 1 else { return }
        lastKeyLook = now
        guard let k = KeyFinder.find(sound.chroma) else { return }
        // The first key found is used at once; a change of key only once it is heard twice in a row (a second
        // apart), so a passing chord never moves the scale under the player's fingers.
        let notes = KeyFinder.notes(tonic: k.tonic, minor: k.minor)
        if !keyKnown || (candidateKey?.tonic == k.tonic && candidateKey?.minor == k.minor) {
            if notes != keyNotes { Trace.note("piano key: \(k.tonic) \(k.minor ? "minor" : "major")") }
            keyNotes = notes
            keyKnown = true
            candidateKey = nil
        } else if notes != keyNotes {
            candidateKey = k
        }
    }

    private func clicked(at screenPoint: NSPoint) {
        guard phase == .active, let scr = screen else { return }
        let p = NSPoint(x: screenPoint.x - scr.frame.minX, y: screenPoint.y - scr.frame.minY)
        guard let t = tile(at: p) else { return }
        t.glow = 1
        if t.y <= 0 && t.vy <= 0 { t.vy = sqrt(2 * Physics.gravity * t.weight * Physics.clickHop) }
        for delay in [0.3, 1.0, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.pollDock() }
        }
    }

    // MARK: pointer

    /// Only the icons' places in the Dock (where their shadows are) respond to the pointer;
    /// a flying icon is not a target, the mouse passes through it.
    private func tile(at p: NSPoint) -> DockTile? {
        let dockBand = NSRect(x: glassRect.minX, y: cellY - slide - 6, width: glassRect.width, height: cellH + 6)
        guard dockBand.contains(p) else { return nil }
        return tiles.first { !$0.isSeparator && !$0.leaving && p.x >= $0.x && p.x < $0.x + $0.width }
    }

    /// On a divider (a separator), with a little room around it.
    private func onDivider(_ p: NSPoint) -> Bool {
        let band = NSRect(x: glassRect.minX, y: glassRect.minY - slide, width: glassRect.width, height: glassRect.height)
        guard band.contains(p) else { return false }
        return tiles.contains { $0.isSeparator && !$0.leaving && p.x >= $0.x - 4 && p.x < $0.x + $0.width + 4 }
    }

    /// Accept the mouse only over the Dock and the icons; let it through everywhere else.
    private func trackPointer() {
        guard let w = window, let scr = screen else { return }
        // The replica takes the pointer over the Dock in every phase, so the real Dock underneath never
        // sees it (that is what showed a second, real name label). Clicks still count only while active.
        if icons.hovered != nil { icons.hovered = nil }         // labels are drawn by the label view
        let m = NSEvent.mouseLocation
        let p = NSPoint(x: m.x - scr.frame.minX, y: m.y - scr.frame.minY)
        if passThrough {
            if labels.hovered != nil { labels.hovered = nil }   // names come from the real Dock
            // The real Dock takes the mouse, except on its divider: that one is shown but can't be dragged
            // (a Dock resized while dancing would not line up). The replica takes those clicks and ignores them.
            let ignore = !onDivider(p)
            if w.ignoresMouseEvents != ignore { w.ignoresMouseEvents = ignore }
            return
        }
        let over = tile(at: p)
        // Our own name label, only while the real Dock is out of sight (so there is never a second one).
        var label = (worksAsDock && !realDockShowing) ? over : nil
        // Turning off with the pointer resting on an icon: its name stays, as long as the pointer stays on it.
        if label == nil, phase == .landing || phase == .leaving, let held = labels.hovered, held === over {
            label = held
        }
        // After the dance, the pointer going up off the Dock: the Dock goes down a moment later, and the name
        // goes down with it (not before it), like the Dock's own label.
        if label == nil, phase == .leaving, let held = labels.hovered,
           !glassRect.offsetBy(dx: 0, dy: -slide).insetBy(dx: 0, dy: -2).contains(p), p.y > glassRect.maxY - slide {
            label = held
        }
        if labels.hovered !== label { labels.hovered = label }
        let onGlass = glassRect.offsetBy(dx: 0, dy: -slide).insetBy(dx: 0, dy: -2).contains(p)
        let ignore = over == nil && !onGlass && pressedTile == nil
        if w.ignoresMouseEvents != ignore { w.ignoresMouseEvents = ignore }
    }

    private func press(at p: NSPoint) {
        guard worksAsDock, let t = tile(at: p) else { return }
        pressedTile = t
        t.pressed = true
    }

    private func release(at p: NSPoint) {
        guard let t = pressedTile else { return }
        pressedTile = nil
        t.pressed = false
        guard worksAsDock, tile(at: p) === t else { return }
        open(t)
    }

    private func menu(at p: NSPoint) {
        guard worksAsDock, let t = tile(at: p) else { return }
        let el = t.element
        probeQueue.async { _ = AXUIElementPerformAction(el, "AXShowMenu" as CFString) }
    }

    /// Same as clicking the real Dock item: opens / brings forward the app, folder, or Trash.
    private func open(_ t: DockTile) {
        let el = t.element
        probeQueue.async { _ = AXUIElementPerformAction(el, kAXPressAction as CFString) }
        t.glow = 1
        if t.y <= 0 && t.vy <= 0 {                       // a small hop, like the Dock's launch bounce
            t.vy = sqrt(2 * Physics.gravity * t.weight * Physics.clickHop)
        }
        for delay in [0.3, 1.0, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.pollDock() }
        }
    }

    // MARK: frame

    @objc private func frame(_ link: CADisplayLink) {
        let now = link.timestamp
        var dt = now - lastFrame
        lastFrame = now
        if phase == .active, dt > 0, dt < 1 {             // how smoothly the dance ran (written to the log at the end)
            frameCount += 1
            frameTime += dt
            if dt > 0.025 { slowFrames += 1 }
        }
        if dt <= 0 || dt > 0.1 { dt = 1.0 / 60.0 }

        animateLayout(dt: dt)

        var sound = AudioFrame()
        var cloudTarget: CGFloat = 0
        let age = now - phaseStart
        switch phase {
        case .off, .preparing:
            return
        case .entering:
            cloudTarget = 1
            if handoff == .crossfade {
                // 1. appear exactly over the real Dock, 2. the real Dock hides underneath, 3. dance.
                window?.alphaValue = smooth(CGFloat(age / Metrics.fadeInSeconds))
                if coverMode || startedWithAutohide {
                    // Nothing to hide: the replica now covers the real Dock exactly (an auto-hide Dock goes
                    // down by itself once the pointer leaves it, out of sight under the replica).
                    if age >= Metrics.fadeInSeconds + 0.05 { beginActive(now: now) }
                } else {
                    if age >= Metrics.fadeInSeconds && !realDockHandled {
                        realDockHandled = true
                        if RealDock.autohide { RealDock.tuck() } else { RealDock.change(to: true) }
                    }
                    if age >= Metrics.fadeInSeconds + Metrics.handoffSeconds { beginActive(now: now) }
                }
            } else {
                let t = min(1.0, age / Metrics.slideInSeconds)
                slide = hideDistance * CGFloat(pow(1 - t, 3))
                if t >= 1.0 { beginActive(now: now) }
            }
        case .active:
            cloudTarget = 1
            if listening { sound = audio.read() }       // not listening: only the piano moves the Dock
            meterLevel = sound.level
            meterEnv = sound.env
            meterSpec = sound.spec
            stepPhysics(now: now, dt: dt, landing: false, sound: sound)
            resetGesture(dt: dt)
        case .landing:
            cloudTarget = 1                          // the liquid plays its exit (drains) while the icons land
            stepPhysics(now: now, dt: dt, landing: true, sound: sound)
            if exitToReal {
                // The real Dock shows through from the top down with the curtain of light; the replica is gone
                // when the curtain has passed and the icons are down.
                let down = tiles.allSatisfy { $0.y < 0.5 }
                if (updateWipe(now: now, dt: dt) && down) || now - exitStart > 2.4 { teardown(); return }
                break
            }
            if startedWithAutohide && !exitToReal {
                // The real Dock is hidden underneath: the frosted picture goes with the liquid, leaving the
                // replica's glass over the live screen (real see-through, like the Dock itself).
                let p = CGFloat((now - exitStart) / FluidView.exitSeconds)
                backdrop?.alphaValue = 1 - smooth(p)
            }
            if wipe != nil, updateWipe(now: now, dt: dt) {
                endWipe()                              // the real Dock's picture is fully in: the linger
                icons.iconAlpha = 0
            }
            let settled = tiles.allSatisfy { $0.y == 0 } && now - exitStart >= FluidView.exitSeconds + 0.18
            if (settled && age > 0.85) || age > 1.4 {
                phase = .leaving
                phaseStart = now
                lingerAway = 0
                // If the pointer is still on the Dock, or the Dock is normally always shown, the real Dock
                // comes back up underneath and the replica fades into it: the Dock never leaves the screen,
                // only the liquid plays its exit. Otherwise the replica slides away like an auto-hide Dock.
                let alwaysShown = RealDock.changed && !RealDock.original
                if startedWithAutohide {
                    handoff = pointerOnDock() ? .linger : .slide
                } else if pointerOnDock() || alwaysShown {
                    if RealDock.autohide { RealDock.change(to: false) }
                    handoff = .crossfade
                } else {
                    handoff = .slide
                }
                if handoff == .slide && wipe != nil { endWipe(); icons.iconAlpha = 0 }  // down as the real Dock
            }
        case .leaving:
            cloudTarget = 1
            if handoff == .crossfade {
                // The real Dock is (or comes back) underneath; the replica fades away on top of it.
                let wait = coverMode ? 0 : Metrics.returnSeconds
                let t = (age - wait) / Metrics.fadeOutSeconds
                window?.alphaValue = 1 - smooth(CGFloat(t))
                if t >= 1 { teardown(); return }
            } else if handoff == .linger {
                cloudTarget = 0
                let unchanged = tiles.count == startTileCount && abs(glassRect.width - startGlassWidth) < 1
                if wipe != nil {
                    if updateWipe(now: now, dt: dt) { endWipe(); icons.iconAlpha = 0 }
                } else if photo != nil && unchanged {
                    if photoFadeStart == nil { photoFadeStart = now }
                    let a = smooth(CGFloat((now - (photoFadeStart ?? now)) / 0.4))
                    photo?.alphaValue = a                 // the real Dock, pixel for pixel, over the replica
                    if a >= 1 { icons.iconAlpha = 0 }
                }
                if pointerOnDock() { lingerAway = 0 } else { lingerAway += dt }
                if lingerAway > 0.25 {                    // the pointer has left: down, like the Dock
                    handoff = .slide
                    phaseStart = now
                    if wipe != nil { endWipe(); icons.iconAlpha = 0 }
                    DockGuard.stop()
                }
            } else {
                let t = min(1.0, age / Metrics.slideOutSeconds)
                slide = hideDistance * CGFloat(t * t * t)
                backdrop?.alphaValue = min(backdrop?.alphaValue ?? 0, 1 - smooth(CGFloat(t)))   // nothing left behind
                if t >= 1.0 { teardown(); return }
            }
        }
        // The cloud fades in as the mode starts and out as the icons land.
        presence += (cloudTarget - presence) * CGFloat(1 - exp(-dt / (cloudTarget > presence ? 0.35 : 0.20)))
        trackPointer()
        // A clicked icon glows for a moment.
        let kg = CGFloat(exp(-dt / 0.25))
        for t in tiles where t.glow > 0 { t.glow = t.glow > 0.01 ? t.glow * kg : 0 }
        let kf = CGFloat(exp(-dt / 0.16))
        for t in tiles where t.flash > 0 { t.flash = t.flash > 0.02 ? t.flash * kf : 0 }
        // The sharp strip below the glass: kept only while the real Dock may still be sliding down through it.
        if let st = strip {
            if startedWithAutohide && realDockShowing && phase != .leaving { stripHoldUntil = max(stripHoldUntil, now + 0.6) }
            let want: CGFloat = now < stripHoldUntil ? 1 : 0
            if st.alphaValue != want {
                let k = CGFloat(1 - exp(-dt / 0.12))
                st.alphaValue = abs(want - st.alphaValue) < 0.01 ? want : st.alphaValue + (want - st.alphaValue) * k
            }
        }
        refreshBackdrop(now: now)
        if now - lastPlacement > 0.25 {     // stay right above the Dock bar (a click can raise it), or on top
            lastPlacement = now
            placeAboveDock()
        }
        applyLayout()
        aura?.update(dt: dt, audio: sound, presence: presence)
    }

    /// The backdrop's area for a given glass: the glass and 2 pt around it.
    /// The glass (2 pt more) and the strip under it down to the screen edge, where a hiding Dock passes.
    static func region(for glass: CGRect, screen: NSScreen) -> CGRect {
        CGRect(x: glass.minX - 1, y: 0, width: glass.width + 2, height: glass.maxY + 1)
            .intersection(CGRect(origin: .zero, size: screen.frame.size))
    }

    /// Keep the picture behind the Dock current: a window may have moved behind it, the Dock may have grown,
    /// or another Space (a full-screen app) may now be showing.
    /// One picture of the area (glass and down to the screen edge): frosted inside the glass, sharp below it.
    private func showBackdrop(_ image: CGImage, region: CGRect, glass: CGRect, scale: CGFloat) {
        let bottom = min(region.maxY, max(0, glass.minY - 1))     // where the glass ends
        let topH = region.maxY - bottom
        let rows = min(image.height, max(1, Int((topH / max(1, region.height)) * CGFloat(image.height))))
        let top = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: rows))
        let low = rows < image.height
            ? image.cropping(to: CGRect(x: 0, y: rows, width: image.width, height: image.height - rows)) : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop?.frame = CGRect(x: region.minX, y: bottom, width: region.width, height: topH)
        backdrop?.layer?.contents = Frost.apply(top ?? image, scale: scale)
        strip?.frame = CGRect(x: region.minX, y: region.minY, width: region.width, height: bottom - region.minY)
        strip?.layer?.contents = low
        CATransaction.commit()
    }

    private func refreshBackdrop(now: Double) {
        guard phase == .active, let scr = screen, let back = backdrop, !back.isHidden, !backdropBusy else { return }
        // Frosted, the picture needs no refreshing while things move behind it: only when the Dock changes
        // size, or another Space (a full-screen app) is showing.
        let wanted = ReplicaController.region(for: glassTarget, screen: scr)
        guard wanted != backdropRegion || lastBackdrop == 0 else { return }

        backdropBusy = true
        lastBackdrop = now
        let region = ReplicaController.region(for: glassTarget, screen: scr)
        Backdrop.capture(region: region, screenHeight: scr.frame.height, scale: scr.backingScaleFactor) { [weak self] image in
            guard let self = self else { return }
            self.backdropBusy = false
            guard let image = image, self.phase != .off else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.backdropRegion = region
            self.showBackdrop(image, region: region, glass: self.glassTarget, scale: scr.backingScaleFactor)
            CATransaction.commit()
        }
    }

    // MARK: physics

    /// Turning off, organically: every icon keeps its own flight and bounce, nothing is overridden. Gravity
    /// (the magnet) grows as the liquid leaves, the bounces lose their spring, and a soft lid that comes down
    /// with the curtain of light catches whatever is still high and draws it down after the liquid.
    private func organicExit(now: Double, dt: Double) {
        let p = CGFloat(min(1, max(0, (now - exitStart) / FluidView.exitSeconds)))
        let eased = p * p * (3 - 2 * p)
        let lid = exitLid * (1 - eased)
        let omegaSquash: CGFloat = sqrt(Physics.squashStiffness)
        let stepT = CGFloat(Physics.step)
        exitAccumulator += dt
        while exitAccumulator >= Physics.step {
            exitAccumulator -= Physics.step
            for t in tiles {
                if t.y > 0 || t.vy > 0 {
                    let g = Physics.gravity * t.weight * (1 + 1.3 * eased)
                    t.vy -= g * stepT
                    if t.y > lid {                                   // the lid's soft pull
                        t.vy -= 90 * (t.y - lid) * stepT
                        t.vy *= CGFloat(exp(-6 * Double(stepT)))
                    }
                    t.y += t.vy * stepT
                    if t.y <= 0 {
                        t.y = 0
                        let impact = abs(t.vy)
                        if impact > 150 { t.squashV += impact * Physics.impactSquash * omegaSquash }
                        let rebound = impact * Physics.restitution * (1 - eased)
                        t.vy = rebound >= Physics.restSpeed ? rebound : 0
                    }
                }
                let airborne = t.y > 0.5
                let stretch: CGFloat = airborne ? -Physics.maxStretch * clamp01(abs(t.vy) / 2600) : 0
                let sAccel = Physics.squashStiffness * (stretch - t.squash) - 2 * Physics.squashDamping * omegaSquash * t.squashV
                t.squashV += sAccel * stepT
                t.squash = max(-0.15, min(0.22, t.squash + t.squashV * stepT))
            }
        }
    }

    /// How far an icon is from the middle of the Dock: 0 = centre, 1 = end.
    private func spread(_ t: DockTile) -> CGFloat {
        let half = max(1, glassRect.width / 2)
        return clamp01(abs(t.x + t.width / 2 - glassRect.midX) / half)
    }

    /// Each icon's taste per instrument: bass leans to the middle of the Dock, hats to the ends,
    /// snare to the ring in between; the kick reaches everyone. Times its personal +-20%.
    private func taste(_ t: DockTile) -> [CGFloat] {
        let u = spread(t)
        let ring = CGFloat(exp(-pow(Double((u - 0.5) / 0.3), 2)))
        let base: [CGFloat] = [1.05 - 0.2 * u, 1.3 - 0.8 * u, 0.75 + 0.55 * ring, 0.45 + 1.1 * u]
        return (0..<4).map { base[$0] * t.taste[$0] }
    }

    /// Taeem 5.138's music physics: attacks add momentum at any height, gaps in the music strengthen
    /// gravity (the magnet), an energy guard keeps icons below the screen top. Each icon hears the same
    /// beats through its own taste and flies with its own weight. Squash on landing, stretch in flight.
    private func stepPhysics(now: Double, dt: Double, landing: Bool, sound: AudioFrame) {
        if landing { organicExit(now: now, dt: dt); return }
        if !landing {
            runLoop(now: now)
            // Held keys keep the liquid welling up under their icons.
            for (key, since) in heldKeys where now - since > 0.12 {
                let group = keyGroup(key)
                guard !group.isEmpty else { continue }
                let xs = group.map { icons.restRect($0).midX }
                let x = ((xs.min() ?? 0) + (xs.max() ?? 0)) / 2
                aura?.sustain(at: (x - glassRect.minX) / max(1, glassRect.width),
                              strength: smooth(CGFloat((now - since) / 1.2)), dt: dt)
            }
            applyKeyHits(now: now)
            followKey(now: now, sound: sound)
            history.append(contentsOf: queue.drain())
            // A beat becomes real when you hear it (Bluetooth output is later than the tap).
            history.removeAll { e in
                guard e.t + syncSeconds <= now else { return false }
                let k = e.kind.rawValue
                // Groove: once the beat is clear, hits on it count a little more and weak hits off it less,
                // so busy or noisy mixes still dance to the song's pulse.
                var strength = CGFloat(e.strength)
                let sub: Double = e.kind == .hat ? 4 : 2
                if let on = groove.onGrid(e.t, subdivision: sub) {
                    strength *= on ? 1.12 : (strength < 0.4 ? 0.6 : 0.9)
                }
                if e.kind == .kick && e.strength > 0.25 { groove.kick(e.t) }
                strength = min(1, strength)
                pending[k] = max(pending[k], strength)
                aura?.hit(e.kind, strength: strength)
                return true
            }
            audioAge = min(Physics.warmupSeconds, max(0, audioAge + (sound.level > 0.015 ? dt : -2 * dt)))
            pull += (sound.magnet - pull) * CGFloat(1 - exp(-dt * (sound.magnet > pull ? 19 : 26)))
            levelFast += (sound.level - levelFast) * CGFloat(1 - exp(-dt / 0.3))
            levelSlow += (sound.level - levelSlow) * CGFloat(1 - exp(-dt / 6))
        } else {
            history.removeAll()
            pending = [0, 0, 0, 0]
        }

        let g = Physics.gravity
        let warmup = smooth(CGFloat(audioAge / Physics.warmupSeconds))
        let env = sound.env
        let phrase = clamp01(0.62 * env[0] + 0.38 * env[1])
        let pullTerm: CGFloat = Physics.pullStrength * pull * (1 - 0.65 * phrase)
        let musicGravity: CGFloat = g * (1 + pullTerm - 0.10 * phrase * warmup)
        let sharedGravity: CGFloat = landing ? g * Physics.landingGravityMul : musicGravity
        let bounce: CGFloat = landing ? Physics.landingRestitution : Physics.restitution
        let stepT = CGFloat(Physics.step)
        let omega: CGFloat = sqrt(Physics.squashStiffness)
        let tastes = tiles.map { taste($0) }
        // The song's dynamics, relative to itself (the input is loudness-normalised, so system volume does
        // not enter): a drop or a chorus against the last seconds jumps a little bigger, a breakdown smaller.
        let dynamics: CGFloat = landing ? 1 : min(Physics.dynamicsMax, max(Physics.dynamicsMin,
            1 + 0.5 * (levelFast / max(0.04, levelSlow) - 1)))

        accumulator += dt
        while accumulator >= Physics.step {
            accumulator -= Physics.step
            // Beats are spent in the first step that sees them.
            var beat: [CGFloat] = [0, 0, 0, 0]
            for v in 0..<4 { beat[v] = pending[v] * warmup * Physics.voiceWeight[v]; pending[v] = 0 }

            for (i, t) in tiles.enumerated() {
                if t.jumpable, let at = t.ejectAt {
                    if now < at { t.y = 0; t.vy = 0; continue }      // held at rest until the wave arrives
                    t.ejectAt = nil
                    if !audio.hearsSound { continue }                // nothing playing: they just stay put
                    let spread = CGFloat((t.seed * 53 + 7) % 10) / 10
                    let h = Physics.ejectHeight * (0.7 + 0.6 * spread) * t.gain
                    t.vy = sqrt(2 * Physics.gravity * t.weight * h)
                    t.squash = 0.16                                  // squeezed by the pressure, then released
                    t.squashV = -6
                    continue
                }
                if t.jumpable {
                    let w = i < tastes.count ? tastes[i] : [1, 1, 1, 1]
                    let kick = beat[0] * w[0], bass = beat[1] * w[1], snare = beat[2] * w[2], hat = beat[3] * w[3]
                    let accent = clamp01(max(kick, 0.82 * bass) + 0.30 * snare + 0.12 * hat)
                    let lowPush: CGFloat = Physics.impulse[0] * kick + Physics.impulse[1] * bass
                    let highPush: CGFloat = Physics.impulse[2] * snare + Physics.impulse[3] * hat
                    let impulse = (lowPush + highPush) * t.gain * dynamics
                    let gOwn = g * t.weight
                    // A held piano key keeps its icons up: lighter, and slowed when falling (like a sustained note).
                    let effectiveGravity = sharedGravity * t.weight
                    let ceiling = t.ceiling
                    let safeHeight = ceiling * 0.90

                    if let at = t.hops.first, now >= at {
                        t.hops.removeFirst()
                        if t.y <= 2 { t.vy = max(t.vy, sqrt(2 * gOwn * t.hopHeight)) }
                    }
                    // A held piano key that came down while still held: it rises again into its float.
                    if t.hold > 0 && t.y <= 0 && t.vy <= 0 && now - t.holdSince > 0.12 { t.vy = 70 }
                    if t.y <= 0 && t.vy <= 0 {
                        t.y = 0; t.vy = 0
                        t.rest -= Physics.step
                        if t.rest <= 0.035 && impulse > 20 && ceiling > 3 {
                            let shaped: CGFloat = (14 + 330 * pow(accent, 1.35) + 16 * hat) * dynamics
                            let peak: CGFloat = min(safeHeight, min(Physics.maxPeak, shaped * t.gain))
                            t.vy = sqrt(2 * gOwn * peak)
                        }
                    } else if impulse > 8 && ceiling > 3 {
                        let limit = sqrt(2 * gOwn * min(Physics.maxLimitHeight, max(40, ceiling)))
                        let headroom = 1 - 0.72 * clamp01(max(0, t.vy) / limit)
                        // Full attacks at ordinary heights; fade only near the screen top.
                        let nearTop = smooth((t.y / max(1, safeHeight) - 0.70) / 0.30)
                        t.vy = min(limit, t.vy + impulse * headroom * (1 - nearTop))
                    }

                    if t.y > 0 || t.vy > 0 {
                        // Energy guard: the projected apex never passes the safe height.
                        if t.vy > 0 { t.vy = min(t.vy, sqrt(2 * gOwn * 0.90 * max(0, safeHeight - t.y))) }
                        if t.hold > 0 {
                            // A held key: a tap first (a plain arc), then it eases into floating, as if the
                            // note held it up: a height that grows a little while held, bobbing softly. Let go,
                            // and gravity has it again.
                            let age = now - t.holdSince
                            let b = smooth(CGFloat((age - 0.12) / 0.3))
                            let grow = smooth(CGFloat(age / 1.2))
                            let bob = 5 * CGFloat(sin(age * 4.6 + Double(t.seed)))
                            let target = min(safeHeight * 0.85, t.holdBase * (0.7 + 0.5 * grow) + bob)
                            let spring = 52 * (target - t.y) - 8 * t.vy
                            t.vy += ((1 - b) * -effectiveGravity + b * spring) * stepT
                        } else {
                            t.vy -= effectiveGravity * stepT
                        }
                        t.y += t.vy * stepT
                        if t.y > ceiling { t.y = ceiling; t.vy = -abs(t.vy) * 0.18 }
                        if t.y <= 0 {
                            t.y = 0
                            let impact = abs(t.vy)
                            if impact > 150 { t.squashV += impact * Physics.impactSquash * omega }

                            let rebound = min(impact * bounce, sqrt(2 * effectiveGravity * min(16, ceiling * 0.5)))
                            t.vy = rebound >= Physics.restSpeed ? rebound : 0
                            if t.vy == 0 {
                                // Its own pause on the Dock, different each landing.
                                t.landings += 1
                                t.rest = 0.040 + 0.012 * Double((t.seed * 3 + t.landings * 7) % 6)
                            }
                        }
                    }
                } else if t.y > 0 {
                    t.y = 0; t.vy = 0
                }

                // Squash and stretch: a damped spring toward "stretched by speed" in flight, round at rest.
                let airborne = t.y > 0.5
                let target: CGFloat = airborne ? -Physics.maxStretch * clamp01(abs(t.vy) / 2600) : 0
                let accel = Physics.squashStiffness * (target - t.squash) - 2 * Physics.squashDamping * omega * t.squashV
                t.squashV += accel * stepT
                t.squash = max(-0.15, min(0.22, t.squash + t.squashV * stepT))
            }
        }
    }
}

// MARK: - Menu-bar icon

/// The menu-bar icon (26 × 18 points). Off: a little Dock, a pill with a folder and two apps standing on its
/// middle line and rising above its top edge. On: the pill rises into a rounded rectangle and fills with
/// liquid that covers them; the liquid then lives with the computer's sound.
///
/// Built from Core Animation layers, so the rise and the fall are played by the window server itself: they
/// stay smooth even while the app is busy starting the Dock. Only the liquid's surface is computed here, a
/// small wave simulation (a row of springs) that the music keeps kicking: the kick splashes, the snare
/// flicks, the hats ripple, the bass sloshes the whole volume from side to side, and the loudness lifts it.
final class MenuBarIcon {
    static let size = NSSize(width: 26, height: 18)
    private static let x0: CGFloat = 1, x1: CGFloat = 25, bottom: CGFloat = 17.2
    private static let topOff: CGFloat = 11, topOn: CGFloat = 1.2
    private static let lineWidth: CGFloat = 1.5

    private final class Host: NSView {
        var onAppearance: (() -> Void)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }          // clicks go to the button
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); onAppearance?() }
    }

    private let host = Host(frame: NSRect(origin: .zero, size: MenuBarIcon.size))
    private let outline = CAShapeLayer()
    private let icons = CAShapeLayer()
    private let clip = CAShapeLayer()
    private let liquidBox = CALayer()
    private let liquid = CAShapeLayer()
    private let badge = CAShapeLayer()           // the update dot, just past the icon's top right corner
    private var on = false
    private var timer: Timer?
    private var last = CACurrentMediaTime()
    /// level 0…1 and the four drum envelopes (kick, bass, snare, hats), 0…1
    var meter: () -> MeterFrame = { MeterFrame() }

    // The liquid's surface is one big wave: the volume's own ways of sloshing (its first three modes), each a
    // lightly damped pendulum the music keeps pushing. Mode 1 rocks it from side to side, mode 2 lifts the
    // middle while the sides fall (and back), mode 3 is a quicker S. Together they travel and break.
    // Weight: the modes swing slowly, the music pushes them through a soft "drive" (a push builds over a
    // tenth of a second instead of a kick of speed), and they are capped gently, so it heaves and settles
    // like a real volume of water, not a jittering line.
    private var amp: [CGFloat] = [0, 0, 0], vel: [CGFloat] = [0, 0, 0], drive: [CGFloat] = [0, 0, 0]
    private static let omega: [CGFloat] = [2 * .pi * 0.75, 2 * .pi * 1.15, 2 * .pi * 1.7]
    private static let damping: [CGFloat] = [1.1, 1.5, 2.2]
    private static let cap: [CGFloat] = [3.8, 2.6, 1.2]

    // On top of that heavy swell, the details: a row of little "icons" across the liquid, each with its own
    // weight and taste, the way the Dock's icons have them: the bass leans to the middle, the hats to the
    // ends, the snare to the ring in between, the kick reaches everyone. Hits throw them up, a gap in the
    // music pulls them down harder (the magnet), springs to their neighbours make one surface of them, the
    // spectrum shapes it gently, and the piano keys strike it where they are (a held key keeps it welling).
    private static let tiles = 13
    private var ty = [CGFloat](repeating: 0, count: MenuBarIcon.tiles)
    private var tv = [CGFloat](repeating: 0, count: MenuBarIcon.tiles)
    private static let weight: [CGFloat] = (0..<MenuBarIcon.tiles).map { (i: Int) -> CGFloat in 0.8 + 0.4 * CGFloat((i * 37 + 11) % 13) / 12 }
    private static let tasteOf: [[CGFloat]] = (0..<MenuBarIcon.tiles).map { (i: Int) -> [CGFloat] in
        let u: CGFloat = abs(CGFloat(i) / CGFloat(MenuBarIcon.tiles - 1) * 2 - 1)        // 0 middle … 1 ends
        let z: CGFloat = (u - 0.5) / 0.3
        let ring: CGFloat = exp(-z * z)
        let personal: CGFloat = 0.85 + 0.3 * CGFloat((i * 53 + 7) % 11) / 10
        let kick: CGFloat = (1.05 - 0.2 * u) * personal
        let bass: CGFloat = (1.3 - 0.8 * u) * personal
        let snare: CGFloat = (0.75 + 0.55 * ring) * personal
        let hats: CGFloat = (0.45 + 1.1 * u) * personal
        return [kick, bass, snare, hats]
    }
    private var magnet: CGFloat = 1
    private var mean: CGFloat = 11, meanV: CGFloat = 0
    private var lastEnv: [CGFloat] = [0, 0, 0, 0]
    private var level: CGFloat = 0
    private var quietFor: Double = 0

    init(button: NSStatusBarButton?) {
        guard let button = button else { return }
        button.image = nil
        button.setAccessibilityLabel("Docktave")
        host.wantsLayer = true
        host.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(host)
        NSLayoutConstraint.activate([
            host.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            host.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            host.widthAnchor.constraint(equalToConstant: MenuBarIcon.size.width),
            host.heightAnchor.constraint(equalToConstant: MenuBarIcon.size.height),
        ])
        guard let root = host.layer else { return }
        let bounds = CGRect(origin: .zero, size: MenuBarIcon.size)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        for l in [outline, icons, clip, liquid] as [CAShapeLayer] {
            l.frame = bounds
            l.contentsScale = scale
        }
        liquidBox.frame = bounds
        liquidBox.contentsScale = scale

        // the outline, with a small clear margin where it passes behind the icons (a fixed mask)
        let (iconPath, haloPath) = MenuBarIcon.iconPaths()
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = CGPath(rect: bounds.insetBy(dx: -4, dy: -4), transform: nil).subtracting(haloPath)
        outline.mask = mask
        outline.fillColor = nil
        outline.lineWidth = MenuBarIcon.lineWidth
        outline.path = MenuBarIcon.shape(on: false)
        icons.path = iconPath
        clip.path = MenuBarIcon.shape(on: false)
        liquidBox.mask = clip
        liquidBox.addSublayer(liquid)
        liquid.path = surfacePath()
        liquid.transform = CATransform3DMakeTranslation(0, MenuBarIcon.size.height, 0)   // waiting below
        root.addSublayer(outline)
        root.addSublayer(icons)
        root.addSublayer(liquidBox)
        badge.frame = bounds
        badge.contentsScale = scale
        badge.path = CGPath(ellipseIn: CGRect(x: MenuBarIcon.size.width + 0.6, y: 0.4, width: 3.6, height: 3.6), transform: nil)
        badge.opacity = 0
        root.addSublayer(badge)
        host.onAppearance = { [weak self] in self?.recolor() }
        recolor()
    }

    private func recolor() {
        let dark = host.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let c = (dark ? NSColor.white : NSColor.black).cgColor
        CATransaction.begin(); CATransaction.setDisableActions(true)
        outline.strokeColor = c
        icons.fillColor = c
        liquid.fillColor = c
        badge.fillColor = c
        CATransaction.commit()
    }

    private static func shape(on: Bool) -> CGPath {
        let top = on ? topOn : topOff
        let hgt = bottom - top
        let r = on ? 4.6 : hgt / 2 - 0.01
        return CGPath(roundedRect: CGRect(x: x0, y: top, width: x1 - x0, height: hgt), cornerWidth: r, cornerHeight: r, transform: nil)
    }

    /// The folder and the two apps, standing on the pill's middle line; and the margin around them.
    private static func iconPaths() -> (CGPath, CGPath) {
        let fw: CGFloat = 6.2, sq: CGFloat = 5.0, gap: CGFloat = 1.6   // (the margins around them meet: no line between)
        let ib: CGFloat = (topOff + bottom) / 2
        let x: CGFloat = (size.width - (fw + 2 * sq + 2 * gap)) / 2
        let y: CGFloat = ib - sq
        let f = CGMutablePath()
        f.move(to: CGPoint(x: x, y: y + 0.9))
        f.addQuadCurve(to: CGPoint(x: x + 1.2, y: y - 0.4), control: CGPoint(x: x, y: y - 0.4))
        f.addLine(to: CGPoint(x: x + 2.6, y: y - 0.4))
        f.addLine(to: CGPoint(x: x + 3.3, y: y + 0.4))
        f.addLine(to: CGPoint(x: x + fw - 1, y: y + 0.4))
        f.addQuadCurve(to: CGPoint(x: x + fw, y: y + 1.4), control: CGPoint(x: x + fw, y: y + 0.4))
        f.addLine(to: CGPoint(x: x + fw, y: ib - 1))
        f.addQuadCurve(to: CGPoint(x: x + fw - 1, y: ib), control: CGPoint(x: x + fw, y: ib))
        f.addLine(to: CGPoint(x: x + 1, y: ib))
        f.addQuadCurve(to: CGPoint(x: x, y: ib - 1), control: CGPoint(x: x, y: ib))
        f.closeSubpath()
        let apps = [CGRect(x: x + fw + gap, y: y, width: sq, height: sq),
                    CGRect(x: x + fw + 2 * gap + sq, y: y, width: sq, height: sq)]
        let ic = CGMutablePath()
        ic.addPath(f)
        for a in apps { ic.addRoundedRect(in: a, cornerWidth: 1.25, cornerHeight: 1.25) }
        var halo: CGPath = f.copy(strokingWithWidth: 1.7, lineCap: .round, lineJoin: .round, miterLimit: 4).union(f)
        for a in apps {
            halo = halo.union(CGPath(roundedRect: a.insetBy(dx: -0.85, dy: -0.85), cornerWidth: 2.0, cornerHeight: 2.0, transform: nil))
        }
        return (ic, halo)
    }

    /// The dot that says an update is waiting.
    func setBadge(_ shown: Bool) {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = badge.presentation()?.opacity ?? badge.opacity
        a.toValue = shown ? 1 : 0
        a.duration = 0.3
        badge.opacity = shown ? 1 : 0
        badge.add(a, forKey: "opacity")
    }

    // MARK: on / off

    func set(on newValue: Bool) {
        guard newValue != on else { return }
        on = newValue
        let dur: CFTimeInterval = on ? 0.9 : 0.7
        let ease = CAMediaTimingFunction(controlPoints: 0.45, 0, 0.25, 1)
        let now = CACurrentMediaTime()
        func move(_ layer: CALayer, _ key: String, to value: Any, delay: CFTimeInterval = 0, duration: CFTimeInterval) {
            let a = CABasicAnimation(keyPath: key)
            a.fromValue = layer.presentation()?.value(forKeyPath: key) ?? layer.value(forKeyPath: key)
            a.toValue = value
            a.duration = duration
            a.beginTime = now + delay
            a.fillMode = .backwards
            a.timingFunction = ease
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.setValue(value, forKeyPath: key)
            CATransaction.commit()
            layer.add(a, forKey: key)
        }
        let target = MenuBarIcon.shape(on: on)
        move(outline, "path", to: target, duration: dur)
        move(clip, "path", to: target, duration: dur)
        // the liquid follows the rising top a moment later; going off, it drains first
        let down = CATransform3DMakeTranslation(0, MenuBarIcon.size.height, 0)
        move(liquid, "transform", to: on ? CATransform3DIdentity : down, delay: on ? 0.12 : 0, duration: on ? dur : dur * 0.8)
        // the apps, once the liquid is over them, are gone (so a deep wave never shows them); back before it drains
        move(icons, "opacity", to: Float(on ? 0 : 1), delay: on ? 0.75 : 0, duration: on ? 0.15 : 0.1)
        if on {
            mean = 11; meanV = 0
            amp = [0, 0, 0]; vel = [0, 0, 0]; drive = [0, 0, 0]
            ty = [CGFloat](repeating: 0, count: MenuBarIcon.tiles); tv = ty; magnet = 1
            quietFor = 0
            if timer == nil {
                last = CACurrentMediaTime()
                let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.step() }
                RunLoop.main.add(t, forMode: .common)
                timer = t
            }
        }
    }

    // MARK: the liquid

    private func step() {
        let now = CACurrentMediaTime()
        var dt = now - last
        last = now
        if dt <= 0 || dt > 0.1 { dt = 1.0 / 60 }
        if !on {
            quietFor += dt
            if quietFor > 1.0 { timer?.invalidate(); timer = nil; return }   // drained: stop computing
        }
        let frame = on ? meter() : MeterFrame()
        let rawLevel = frame.level, rawEnv = frame.env
        var env: [CGFloat] = [0, 0, 0, 0]
        for i in 0..<min(4, rawEnv.count) { env[i] = min(1, max(0, rawEnv[i])) }
        level += (min(1, max(0, rawLevel)) - level) * CGFloat(1 - exp(-dt / 0.25))
        // Rising edges of each drum: the hits.
        var hit: [CGFloat] = [0, 0, 0, 0]
        for i in 0..<4 { hit[i] = max(0, env[i] - lastEnv[i]) }
        lastEnv = env
        func sign() -> CGFloat { Bool.random() ? 1 : -1 }
        // push a mode along the way it already swings (like pushing a swing), or either way if it is still
        func push(_ k: Int, _ by: CGFloat) { drive[k] += (abs(vel[k]) > 0.8 ? (vel[k] > 0 ? 1 : -1) : sign()) * by }
        if hit[0] > 0.06 {                       // kick: the middle heaves, the whole volume lifts
            push(1, 220 * hit[0])
            meanV -= 9 * hit[0]
        }
        if hit[1] > 0.05 { push(0, 160 * hit[1]) }           // bass: rocks it from side to side
        if hit[2] > 0.07 { push(2, 90 * hit[2]) }           // snare: a quick S, small

        let sub = 2
        let h1 = CGFloat(dt) / CGFloat(sub)
        let restMean: CGFloat = 11.2 - 4.0 * level           // quiet: under half full; loud: fuller
        let driveFade = exp(-h1 / 0.1)
        for _ in 0..<sub {
            for k in 0..<3 {
                let w = MenuBarIcon.omega[k]
                vel[k] += (drive[k] - w * w * amp[k] - 2 * MenuBarIcon.damping[k] * vel[k]) * h1
                amp[k] += vel[k] * h1
                drive[k] *= driveFade
                // a soft ceiling: the further past the cap, the harder it is pushed back (no hard stop)
                let c = MenuBarIcon.cap[k]
                if abs(amp[k]) > c { vel[k] -= (amp[k] - (amp[k] > 0 ? c : -c)) * 60 * h1; vel[k] *= 0.97 }
            }
            meanV += (16 * (restMean - mean) - 6 * meanV) * h1   // the level follows heavily, nearly without bounce
            mean += meanV * h1
        }
        stepDetails(dt: CGFloat(dt), env: env, hit: hit, frame: frame)
        mean = max(3, min(15, mean))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        liquid.path = surfacePath()
        CATransaction.commit()
    }

    private func stepDetails(dt: CGFloat, env: [CGFloat], hit: [CGFloat], frame: MeterFrame) {
        let n = MenuBarIcon.tiles
        // the magnet: strong in a gap of the music, weak while it plays
        let playing = max(env[0], env[1], env[2], env[3], level)
        magnet += ((playing < 0.04 ? 1 : 0.25) - magnet) * min(1, dt / 0.4)
        // hits throw the tiles up (y down: negative), each by its taste and weight
        for i in 0..<n {
            let t = MenuBarIcon.tasteOf[i]
            var kick: CGFloat = 0
            for b in 0..<4 where hit[b] > 0.04 { kick += hit[b] * t[b] }
            if kick > 0 { tv[i] -= 26 * kick / MenuBarIcon.weight[i] }
        }
        // the piano keys: a hammer from below where the key is, the neighbours a little
        for u in frame.taps {
            let c = u * CGFloat(n - 1)
            for i in 0..<n {
                let d = (CGFloat(i) - c) / 1.3
                tv[i] -= 22 * exp(-d * d)
            }
        }
        // the spectrum: low in the middle, high toward the ends (mirrored), a soft lift
        var lift = [CGFloat](repeating: 0, count: n)
        if !frame.spec.isEmpty {
            let m = frame.spec.count
            for i in 0..<n {
                let u = abs(CGFloat(i) / CGFloat(n - 1) * 2 - 1)
                let k = min(m - 1, max(0, Int((u * CGFloat(m - 1)).rounded())))
                lift[i] = -1.6 * min(1, frame.spec[k])
            }
        }
        for u in frame.held {                                   // a held key keeps the liquid welling up there
            let c = u * CGFloat(n - 1)
            for i in 0..<n { let d = (CGFloat(i) - c) / 1.6; lift[i] -= 2.2 * exp(-d * d) }
        }
        let sub = 3
        let h1 = dt / CGFloat(sub)
        let stiff: CGFloat = 70 + 110 * magnet                  // gravity, stronger in the gaps
        for _ in 0..<sub {
            var a = [CGFloat](repeating: 0, count: n)
            for i in 0..<n {
                let l = ty[max(0, i - 1)], r = ty[min(n - 1, i + 1)]
                let neighbours = 260 * (l + r - 2 * ty[i])
                a[i] = (neighbours - stiff * (ty[i] - lift[i]) - 5.5 * tv[i]) / MenuBarIcon.weight[i]
            }
            for i in 0..<n { tv[i] += a[i] * h1; ty[i] += tv[i] * h1 }
        }
        // an energy guard, like the Dock's: never over the top, never through the floor
        for i in 0..<n {
            if ty[i] < -4.5 { ty[i] = -4.5 + (ty[i] + 4.5) * 0.3; tv[i] *= 0.5 }
            if ty[i] > 3 { ty[i] = 3; tv[i] = min(tv[i], 0) }
        }
    }

    /// The details at a point across (−1 … 1), smooth between the tiles (Catmull-Rom).
    private func detail(at u: CGFloat) -> CGFloat {
        let n = MenuBarIcon.tiles
        let f = (u + 1) / 2 * CGFloat(n - 1)
        let i = min(n - 2, max(0, Int(f)))
        let t = f - CGFloat(i)
        let p0 = ty[max(0, i - 1)], p1 = ty[i], p2 = ty[i + 1], p3 = ty[min(n - 1, i + 2)]
        let t2 = t * t, t3 = t2 * t
        let a = 2 * p1 + (p2 - p0) * t
        let b = (2 * p0 - 5 * p1 + 4 * p2 - p3) * t2
        let c = (3 * p1 - p0 - 3 * p2 + p3) * t3
        return 0.5 * (a + b + c)
    }

    /// The surface (the three modes added up, and the details) and everything below it.
    private func surfacePath() -> CGPath {
        let xa = MenuBarIcon.x0 - 1, xb = MenuBarIcon.x1 + 1
        let p = CGMutablePath()
        let n = 40
        for i in 0...n {
            let u = CGFloat(i) / CGFloat(n) * 2 - 1                 // −1 … 1 across
            let swell: CGFloat = amp[0] * sin(.pi / 2 * u) + amp[1] * cos(.pi * u) + amp[2] * sin(1.5 * .pi * u)
            let y = mean + swell + detail(at: u)
            let pt = CGPoint(x: xa + (xb - xa) * CGFloat(i) / CGFloat(n), y: y)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.addLine(to: CGPoint(x: xb, y: MenuBarIcon.size.height + 2))
        p.addLine(to: CGPoint(x: xa, y: MenuBarIcon.size.height + 2))
        p.closeSubpath()
        return p
    }
}

// MARK: - Updates

/// New versions come from the GitHub releases of Tomashiyahu/Docktave: each release carries a zip of the
/// version's folder (the source, the installer, the icon). Updating = download it, unpack it, and open its
/// installer in Terminal, exactly what a manual update is.
enum Updates {
    static let repo = "Tomashiyahu/Docktave"

    struct Release {
        let version: String
        let zip: URL
        let page: URL
    }

    /// "1.52" > "1.51", "1.100" > "1.99"
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    static func latest(_ done: @escaping (Release?, String?) -> Void) {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, _, error in
            var release: Release?
            var problem: String?
            if let error = error {
                problem = error.localizedDescription
            } else if let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String {
                let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                let assets = json["assets"] as? [[String: Any]] ?? []
                var zip: URL?
                for a in assets {
                    if let name = a["name"] as? String, name.hasSuffix(".zip"),
                       let link = a["browser_download_url"] as? String { zip = URL(string: link); break }
                }
                let page = URL(string: json["html_url"] as? String ?? "") ?? URL(string: "https://github.com/\(repo)/releases")!
                // No zip attached (or its upload failed)? The release's own source archive has everything
                // the installer needs too.
                if zip == nil, let src = json["zipball_url"] as? String { zip = URL(string: src) }
                if let zip = zip { release = Release(version: version, zip: zip, page: page) }
                else { problem = "The newest release has no download yet." }
            } else {
                problem = "No releases were found."
            }
            DispatchQueue.main.async { done(release, problem) }
        }.resume()
    }

    /// Download, unpack into Application Support, open the installer (Terminal runs it). nil = started.
    static func install(_ r: Release, done: @escaping (String?) -> Void) {
        URLSession.shared.downloadTask(with: r.zip) { tmp, _, error in
            func finish(_ problem: String?) { DispatchQueue.main.async { done(problem) } }
            guard let tmp = tmp, error == nil else { finish(error?.localizedDescription ?? "The download failed."); return }
            let fm = FileManager.default
            guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                finish("No place to unpack the update."); return
            }
            let base = support.appendingPathComponent("Docktave/Updates/\(r.version)", isDirectory: true)
            try? fm.removeItem(at: base)
            do {
                try fm.createDirectory(at: base, withIntermediateDirectories: true)
                let zip = base.appendingPathComponent("Docktave.zip")
                try fm.moveItem(at: tmp, to: zip)
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-x", "-k", zip.path, base.path]
                try unzip.run()
                unzip.waitUntilExit()
                guard unzip.terminationStatus == 0 else { finish("The update couldn't be unpacked."); return }
            } catch {
                finish(error.localizedDescription); return
            }
            var installer: URL?
            if let walk = fm.enumerator(at: base, includingPropertiesForKeys: nil) {
                for case let u as URL in walk where u.lastPathComponent == "Install_Docktave.command" { installer = u; break }
            }
            guard let inst = installer else { finish("The update has no installer."); return }
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: inst.path)
            DispatchQueue.main.async {
                if NSWorkspace.shared.open(inst) { done(nil) } else { done("Terminal couldn't open the installer.") }
            }
        }.resume()
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let replica = ReplicaController()
    private var icon: MenuBarIcon!

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: MenuBarIcon.size.width + 12)   // (room for the update dot)
        if let b = statusItem.button {
            b.target = self
            b.action = #selector(statusClicked(_:))
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        icon = MenuBarIcon(button: statusItem.button)
        icon.meter = { [weak self] in
            guard let r = self?.replica else { return MeterFrame() }
            return r.takeMeter()
        }
        updateIcon()
        menu.delegate = self
        RealDock.restore()                         // in case Docktave quit while the real Dock was hidden
        Geometry.load()
        replica.onStateChange = { [weak self] in self?.updateIcon() }
        replica.iconFrame = { [weak self] in
            guard let b = self?.statusItem.button, let w = b.window else { return nil }
            return w.convertToScreen(b.convert(b.bounds, to: nil))
        }
        replica.installGestures()
        startUpdateChecks()                  // two fingers up on the Dock: start; down: stop
        // Get the slow first-time work done now, while nobody waits: compiling the liquid's GPU program and
        // waking the screen-capture service. Then the first swipe starts as fast as every later one.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            let t0 = CACurrentMediaTime()
            FluidView.prepare()
            // The Dock's items and their icons (the first questions to the Dock are the slow ones).
            if let scr = NSScreen.screens.first, let layout = DockLayout.read(screenHeight: scr.frame.height) {
                for it in layout.items { if let p = it.item.path { _ = NSWorkspace.shared.icon(forFile: p) } }
                // Both kinds of picture, once, so the capture service is awake and ready.
                let r = CGRect(x: layout.glass.minX, y: 0, width: 16, height: 16)
                Backdrop.capture(region: r, screenHeight: scr.frame.height, scale: scr.backingScaleFactor) { _ in }
                Backdrop.capture(region: r, screenHeight: scr.frame.height, scale: scr.backingScaleFactor,
                                 keepDock: true) { _ in }
            }
            // The glass material, so its first use is not the moment the Dock appears.
            let g = NSGlassEffectView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
            GlassMaterial.makeDockGlass(g)
            _ = g.fittingSize
            Trace.note(String(format: "warm-up done in %.0f ms", (CACurrentMediaTime() - t0) * 1000))
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        replica.forceStop()
        RealDock.restore()
    }

    private func updateIcon() {
        icon.set(on: replica.isOn)
    }

    /// The menu (left or right click): About, Open at Login, Quit. The mode itself is switched with the
    /// two-finger swipe on the Dock.
    private func rebuildMenu() {
        menu.removeAllItems()
        let about = NSMenuItem(title: "About Docktave", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        // "How to": opens a small animation at the bottom of this same menu (the menu stays open).
        let demo = NSMenuItem()
        let anim = HowToAnimation(frame: NSRect(x: 0, y: 0, width: 100, height: 0))   // (narrower than the menu: never widens it)
        demo.view = anim
        demo.isHidden = true
        let howTo = NSMenuItem()
        let row = MenuRow(title: "How to")
        row.onClick = {
            let show = !row.open
            row.open = show
            anim.unfold(show, item: demo)
        }
        howTo.view = row
        menu.addItem(howTo)
        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        // Updates: one row that is both the button and its answer (the menu stays open while it checks).
        // A quiet check also runs by itself; when it has found one, the row says Update Now, in bold.
        let upRow = MenuRow(title: "")
        upRow.chevron = false
        upRow.onClick = { [weak self] in self?.updateRowClicked() }
        updateRow = upRow
        if updateState != .checking && updateState != .downloading { updateState = available != nil ? .available : .idle }
        showUpdateState()
        let update = NSMenuItem()
        update.view = upRow
        menu.addItem(update)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Docktave", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        menu.addItem(demo)
    }

    @objc private func statusClicked(_ sender: Any?) {
        rebuildMenu()
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private var aboutWindow: NSWindow?

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        if aboutWindow == nil { aboutWindow = AboutWindow.make() }
        aboutWindow?.center()
        aboutWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: updates

    private var available: Updates.Release?
    private var updateTimer: Timer?

    /// A quiet check soon after launch, then once a day.
    private func startUpdateChecks() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.quietCheck() }
        let t = Timer(timeInterval: 24 * 3600, repeats: true) { [weak self] _ in self?.quietCheck() }
        RunLoop.main.add(t, forMode: .common)
        updateTimer = t
    }

    private func quietCheck() {
        Updates.latest { [weak self] r, _ in
            guard let self = self, let r = r else { return }
            self.available = Updates.isNewer(r.version, than: appVersion) ? r : nil
            self.icon.setBadge(self.available != nil)
        }
    }

    private enum UpdateState { case idle, checking, upToDate, available, failed, downloading, installFailed }
    private var updateState = UpdateState.idle
    private weak var updateRow: MenuRow?

    /// The row's words for each moment.
    private func showUpdateState() {
        guard let row = updateRow else { return }
        row.bold = false
        row.enabled = true
        switch updateState {
        case .idle: row.title = "Check for Updates…"
        case .checking: row.title = "Checking for Updates…"; row.enabled = false
        case .upToDate: row.title = "Docktave is up to date"; row.enabled = false
        case .available: row.title = "Update Now"; row.bold = true
            row.toolTip = available.map { "Docktave \($0.version) is available" }
        case .failed: row.title = "Couldn't Check – Try Again"
        case .downloading: row.title = "Downloading Update…"; row.enabled = false
        case .installFailed: row.title = "Update Failed – Open Release Page"
        }
    }

    private func updateRowClicked() {
        switch updateState {
        case .idle, .failed, .upToDate: checkNow()
        case .available: installLatest()
        case .installFailed: if let r = available { NSWorkspace.shared.open(r.page) }; menu.cancelTracking()
        case .checking, .downloading: break
        }
    }

    private func checkNow() {
        updateState = .checking
        showUpdateState()
        let started = CACurrentMediaTime()
        Updates.latest { [weak self] r, _ in
            guard let self = self else { return }
            // at least a moment of "Checking…", so the answer reads as an answer
            let wait = max(0, 0.6 - (CACurrentMediaTime() - started))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                if let r = r {
                    let newer = Updates.isNewer(r.version, than: appVersion)
                    self.available = newer ? r : nil
                    self.icon.setBadge(newer)
                    self.updateState = newer ? .available : .upToDate
                } else {
                    self.updateState = .failed
                }
                self.showUpdateState()
            }
        }
    }

    /// Update Now: ask GitHub again first, so a newer release than the one found earlier (say, a fixed one)
    /// is the one installed.
    private func installLatest() {
        guard updateState != .downloading else { return }
        updateState = .downloading
        showUpdateState()
        Updates.latest { [weak self] r, _ in
            guard let self = self else { return }
            if let r = r, Updates.isNewer(r.version, than: appVersion) { self.available = r }
            guard let target = self.available else { self.updateState = .idle; self.icon.setBadge(false); self.showUpdateState(); return }
            self.updateState = .idle
            self.install(target)
        }
    }

    private func install(_ r: Updates.Release) {
        guard updateState != .downloading else { return }
        updateState = .downloading
        showUpdateState()
        Updates.install(r) { [weak self] problem in
            guard let self = self else { return }
            if problem == nil {
                self.updateState = .available                  // Terminal is building it; Docktave restarts
                self.menu.cancelTracking()
            } else {
                self.updateState = .installFailed
            }
            self.showUpdateState()
        }
    }

    // The menu is open: our Dock keeps taking clicks and swipes (see MouseCatcher).
    func menuWillOpen(_ menu: NSMenu) { replica.setMenuOpen(true) }
    func menuDidClose(_ menu: NSMenu) {
        replica.setMenuOpen(false)
        // the answer was for this opening of the menu; next time the row offers to check again
        if updateState == .upToDate || updateState == .failed || updateState == .installFailed {
            updateState = available != nil ? .available : .idle
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "Could not change Open at Login"
            a.informativeText = "You can also add Docktave in System Settings > General > Login Items.\n\n\(error.localizedDescription)"
            a.runModal()
        }
    }

    @objc private func quitApp() {
        replica.forceStop()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

// MARK: - About and How to

/// A menu row drawn by hand (a normal item would close the menu when clicked): looks like the others,
/// highlights under the pointer, and shows a small chevron that turns when its content is open.
final class MenuRow: NSView {
    var onClick: (() -> Void)?
    var open = false { didSet { needsDisplay = true } }
    var title: String { didSet { needsDisplay = true } }
    var bold = false { didSet { needsDisplay = true } }
    var chevron = true { didSet { needsDisplay = true } }
    /// false: a status line (grey, not clickable, no highlight)
    var enabled = true { didSet { needsDisplay = true } }
    private var hot = false { didSet { needsDisplay = true } }

    static let font = NSFont.menuFont(ofSize: 0)

    init(title: String) {
        self.title = title
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        autoresizingMask = [.width]
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); hot = false }
    override func mouseEntered(with event: NSEvent) { hot = true }
    override func mouseExited(with event: NSEvent) { hot = false }
    override func mouseUp(with event: NSEvent) { if enabled { onClick?() } }

    override func draw(_ dirtyRect: NSRect) {
        let lit = hot && enabled
        if lit {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 6, yRadius: 6).fill()
        }
        let color: NSColor = lit ? .white : (enabled ? .labelColor : .secondaryLabelColor)
        let font = bold ? NSFont.boldSystemFont(ofSize: MenuRow.font.pointSize) : MenuRow.font
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let str = title as NSString
        let ts = str.size(withAttributes: attrs)
        // (the menu keeps a column for check marks: "Open at Login" has one)
        str.draw(at: NSPoint(x: 22, y: (bounds.height - ts.height) / 2), withAttributes: attrs)
        guard chevron else { return }
        let name = open ? "chevron.up" : "chevron.down"
        if let ch = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold).applying(.init(paletteColors: [hot ? .white : .secondaryLabelColor]))) {
            let sz = ch.size
            ch.draw(in: NSRect(x: bounds.width - 18 - sz.width, y: (bounds.height - sz.height) / 2, width: sz.width, height: sz.height))
        }
    }
}

/// The hand of the gesture drawings: line art traced from a two-finger gesture picture.
enum HandDrawing {
    private static func P(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        NSPoint(x: 44 + (x - 235) * 0.204, y: 74 - (y - 92) * 0.204)
    }
    /// The outline (fingertips at about y 70-74, bottom at about y 2, fingers around x 33-52).
    static func outline() -> NSBezierPath {
        let k: CGFloat = 0.5523
        let p = NSBezierPath()
        func M(_ x: CGFloat, _ y: CGFloat) { p.move(to: P(x, y)) }
        func L(_ x: CGFloat, _ y: CGFloat) { p.line(to: P(x, y)) }
        func C(_ ax: CGFloat, _ ay: CGFloat, _ bx: CGFloat, _ by: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            p.curve(to: P(x, y), controlPoint1: P(ax, ay), controlPoint2: P(bx, by))
        }
        func cap(_ x0: CGFloat, _ x1: CGFloat, _ y: CGFloat) {
            let r = (x1 - x0) / 2, cx = x0 + r
            C(x0, y - r * k, cx - r * k, y - r, cx, y - r)
            C(cx + r * k, y - r, x1, y - r * k, x1, y)
        }
        M(183, 300); L(183, 140); cap(183, 228, 140)
        L(228, 114); cap(228, 273, 114); L(273, 237)
        cap(273, 318, 237); L(318, 268); cap(318, 362, 268)
        L(362, 368); C(362, 415, 325, 447, 283, 447)
        C(250, 447, 226, 432, 208, 412)
        L(116, 306)
        C(100, 288, 110, 265, 132, 267)
        C(140, 268, 146, 273, 152, 279)
        L(176, 303); C(181, 308, 183, 306, 183, 300)
        p.close()
        return p
    }
    /// The short lines between the fingers.
    static func creases() -> NSBezierPath {
        let p = NSBezierPath()
        for (x, y0) in [(228, 140), (273, 237), (318, 268)] as [(CGFloat, CGFloat)] {
            p.move(to: P(x, y0)); p.line(to: P(x, 278))
        }
        return p
    }
}

/// The loop, animated: two fingers swipe up on the Dock (leaving a short trail, like a hand pushed through
/// snow), the Dock fills (its icons stay as outlined holes) and the icons hop out of it; then two fingers
/// swipe down, the Dock empties and all is calm again. It unfolds at the bottom of the menu.
///
/// A small piano button (bottom left, a keyboard) shows the other thing to do, from whatever moment the loop is at:
/// the hand leaves, the Dock fills without hopping, two more apps join, a pointer comes down onto the Dock,
/// number keys appear under it (and under those R to record a loop, delete to pause the listening, + and
/// minus for the volume, [ and ] for the sound) and a little tune is played on them. Off again: all of that goes, the hand comes back, swipes down, and the loop carries on.
final class HowToAnimation: NSView {
    private var timer: Timer?
    private var start = CACurrentMediaTime()
    static let period = 5.2
    static let calm = 4.3                            // a moment of the loop when all is at rest
    static let fullHeight: CGFloat = 310             // (a 150 x 230 box at 1.3, and the separator)
    static let separatorRoom: CGFloat = 11           // its own separator line on top (no separate item: no jump)
    private var unfoldFrom: CGFloat = 0, unfoldTo: CGFloat = 0, unfoldStart: Double = 0
    private var unfoldDone: (() -> Void)?
    private var reveal: CGFloat = 0                 // 0 folded … 1 open

    /// Where the hand sits: its two fingers midway between the icons on the left and those on the right.
    static let handX: CGFloat = 25.5

    private enum Mode { case loop, toPiano, piano, fromPiano }
    private var mode = Mode.loop
    private var modeStart: Double = 0
    private var wantPiano = false
    /// The loop as it was when the piano scene was asked for (it leaves from wherever it is).
    private var snap = (hand: CGFloat(1), fill: CGFloat(0), lift: CGFloat(0), dance: CGFloat(0))
    static let toPianoSeconds = 0.8
    static let pianoPeriod = 5.6

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width]
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Open or close, smoothly (the menu grows or shrinks with it).
    func unfold(_ open: Bool, item: NSMenuItem) {
        if open {
            item.isHidden = false
            if reveal == 0 { start = CACurrentMediaTime(); mode = .loop; wantPiano = false; pianoOpen = 0 }
        }
        unfoldFrom = reveal
        unfoldTo = open ? 1 : 0
        unfoldStart = CACurrentMediaTime()
        unfoldDone = open ? nil : { item.isHidden = true }
        ensureTimer()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { timer?.invalidate(); timer = nil } else { ensureTimer() }
    }

    private func ensureTimer() {
        guard timer == nil, window != nil else { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)              // (menus run their own loop mode)
        timer = t
    }

    private func tick() {
        let now = CACurrentMediaTime()
        if reveal != unfoldTo {
            let k = min(1, (now - unfoldStart) / 0.32)
            let e = CGFloat(1 - pow(1 - k, 3))               // ease out
            reveal = unfoldFrom + (unfoldTo - unfoldFrom) * e
            if k >= 1 { reveal = unfoldTo }
            if k >= 1, unfoldTo == 0 { unfoldDone?(); unfoldDone = nil }
        }
        // The piano scene needs the keys' rows: the menu grows longer for it, and shorter again after
        // (together with everything else, both ways).
        let wantTall: CGFloat = (mode == .toPiano || mode == .piano) ? 1 : 0
        if pianoOpen != wantTall {
            let speed = CGFloat(1.0 / 60) / 0.35
            pianoOpen = wantTall > pianoOpen ? min(1, pianoOpen + speed) : max(0, pianoOpen - speed)
        }
        // Only the height changes; the width stays the small base one (the menu stretches the view to its
        // own width, and keeping the base never asks the menu to grow wider).
        let hgt = max(0, layoutHeight * reveal).rounded()
        if abs(frame.height - hgt) > 0.1 { setFrameSize(NSSize(width: 100, height: hgt)) }
        // Moving between the loop and the piano scene
        switch mode {
        case .loop:
            let t = loopTime(now)
            if wantPiano {
                let l = loopScene(t)
                snap = (hand: l.hand, fill: l.fill, lift: liftAt(now), dance: l.dance)
                mode = .toPiano
                modeStart = now
            }
        case .toPiano:
            if now - modeStart >= HowToAnimation.toPianoSeconds { mode = .piano; modeStart = now }
        case .piano:
            if !wantPiano { mode = .fromPiano; modeStart = now }
        case .fromPiano:
            if now - modeStart >= 1.1 { mode = .loop; start = now - HowToAnimation.calm }
        }
        needsDisplay = true
    }

    // MARK: the piano button

    /// 0 the loop's height … 1 the piano scene's (eased)
    private var pianoOpen: CGFloat = 0
    private var drawnWidth: CGFloat = 200            // the width the menu gives the view (it stretches it)
    /// The box's scale: fitted to the full (piano) height, and the same in both heights.
    private var boxScale: CGFloat {
        min(drawnWidth / 150, (HowToAnimation.fullHeight - HowToAnimation.separatorRoom) / 230)
    }
    /// The loop alone ends a little under the hand (box y −21 of −144); the piano scene needs the whole box.
    private var compactHeight: CGFloat {
        let s = boxScale
        let fh = HowToAnimation.fullHeight - HowToAnimation.separatorRoom
        return HowToAnimation.fullHeight - max(0, (fh - 230 * s) / 2) - 123 * s
    }
    private var layoutHeight: CGFloat {
        let e = pianoOpen * pianoOpen * (3 - 2 * pianoOpen)
        return compactHeight + (HowToAnimation.fullHeight - compactHeight) * e
    }

    private var buttonRect: NSRect {
        // In the corner: the menu keeps about 5 points of its own under its last item, so the button sits 2 above
        // the view's bottom and 7 from its left edge: the same 7 to both edges of the menu.
        NSRect(x: 7, y: bounds.height - layoutHeight + 2, width: 22, height: 18)
    }
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if buttonRect.insetBy(dx: -4, dy: -4).contains(p) { wantPiano.toggle(); needsDisplay = true }
    }

    private func drawButton() {
        let r = buttonRect
        let on = wantPiano
        let back = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        (on ? NSColor.controlAccentColor.withAlphaComponent(0.22) : NSColor.labelColor.withAlphaComponent(0.06))
            .withAlphaComponent((on ? 0.22 : 0.06) * reveal).setFill()
        back.fill()
        let ink = (on ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.8))
        // a little keyboard
        let kb = NSRect(x: r.midX - 7, y: r.midY - 5, width: 14, height: 10)
        let frame = NSBezierPath(roundedRect: kb, xRadius: 2, yRadius: 2)
        ink.withAlphaComponent(reveal).setStroke()
        frame.lineWidth = 1
        frame.stroke()
        let lines = NSBezierPath()
        for i in 1..<4 {
            let x = kb.minX + kb.width * CGFloat(i) / 4
            lines.move(to: NSPoint(x: x, y: kb.minY)); lines.line(to: NSPoint(x: x, y: kb.maxY))
        }
        lines.lineWidth = 0.8
        lines.stroke()
        ink.withAlphaComponent(reveal).setFill()
        for i in 1..<4 {
            let x = kb.minX + kb.width * CGFloat(i) / 4
            NSBezierPath(rect: NSRect(x: x - 1.1, y: kb.minY + kb.height * 0.42, width: 2.2, height: kb.height * 0.58)).fill()
        }
    }

    // MARK: timing

    private static func ease(_ x: Double) -> CGFloat { let t = max(0, min(1, x)); return CGFloat(t * t * (3 - 2 * t)) }
    private static func ramp(_ t: Double, _ a: Double, _ b: Double) -> CGFloat { ease((t - a) / (b - a)) }

    private func loopTime(_ now: Double) -> Double {
        (now - start).truncatingRemainder(dividingBy: HowToAnimation.period)
    }

    /// How high the hand is at a moment (it slides 14 up, later 14 down).
    private func liftAt(_ now: Double) -> CGFloat {
        switch mode {
        case .loop:
            let t = loopTime(now)
            return t < 3.0 ? 14 * HowToAnimation.ramp(t, 0.6, 1.1) : 14 * (1 - HowToAnimation.ramp(t, 3.5, 4.0))
        case .toPiano: return snap.lift + 8 * HowToAnimation.ramp(now - modeStart, 0, 0.3)
        case .piano: return 14
        case .fromPiano: return 14 * (1 - HowToAnimation.ramp(now - modeStart, 0.4, 0.85))
        }
    }

    /// The current swipe (start, end), if any, for the trail.
    private func swipeWindow(_ now: Double) -> (Double, Double)? {
        switch mode {
        case .loop:
            let t = loopTime(now), base = now - t
            return t < 3.0 ? (base + 0.6, base + 1.1) : (base + 3.5, base + 4.0)
        case .toPiano: return snap.hand > 0.3 ? (modeStart, modeStart + 0.3) : nil
        case .piano: return nil
        case .fromPiano: return (modeStart + 0.4, modeStart + 0.85)
        }
    }

    // Small line icons, in a 12 x 12 box: their outline (also the hole they leave in the full Dock), and
    // their inner details.
    private static func iconShape(_ kind: Int, _ r: NSRect) -> NSBezierPath {
        let x = r.minX, y = r.minY
        func P(_ a: CGFloat, _ b: CGFloat) -> NSPoint { NSPoint(x: x + a, y: y + b) }
        switch kind {
        case 0:                                                  // a folder
            let p = NSBezierPath()
            p.move(to: P(6, 0.5))
            p.appendArc(from: P(12, 0.5), to: P(12, 9), radius: 1.6)
            p.appendArc(from: P(12, 9), to: P(6, 9), radius: 1.6)
            p.line(to: P(6.2, 9)); p.line(to: P(5, 10.8))
            p.appendArc(from: P(0, 10.8), to: P(0, 6), radius: 1.4)
            p.appendArc(from: P(0, 0.5), to: P(6, 0.5), radius: 1.6)
            p.close()
            return p
        case 1:                                                  // a trash can (its body)
            let p = NSBezierPath()
            p.move(to: P(1.5, 9.2)); p.line(to: P(10.5, 9.2))
            p.line(to: P(9.6, 1.6))
            p.curve(to: P(8.2, 0.3), controlPoint1: P(9.5, 0.8), controlPoint2: P(8.9, 0.3))
            p.line(to: P(3.8, 0.3))
            p.curve(to: P(2.4, 1.6), controlPoint1: P(3.1, 0.3), controlPoint2: P(2.5, 0.8))
            p.close()
            return p
        default:
            return NSBezierPath(roundedRect: r, xRadius: 3.2, yRadius: 3.2)
        }
    }
    private static func iconDetails(_ kind: Int, _ r: NSRect) -> NSBezierPath? {
        let x = r.minX, y = r.minY
        func P(_ a: CGFloat, _ b: CGFloat) -> NSPoint { NSPoint(x: x + a, y: y + b) }
        switch kind {
        case 0:
            let p = NSBezierPath(); p.move(to: P(0, 7.4)); p.line(to: P(12, 7.4)); return p
        case 1:
            let p = NSBezierPath()
            p.move(to: P(0.4, 10.8)); p.line(to: P(11.6, 10.8))            // the lid
            p.move(to: P(4.5, 10.8)); p.line(to: P(4.9, 12)); p.line(to: P(7.1, 12)); p.line(to: P(7.5, 10.8))
            p.move(to: P(4.7, 7.2)); p.line(to: P(5, 2.3))                  // its ribs
            p.move(to: P(7.3, 7.2)); p.line(to: P(7, 2.3))
            return p
        default:
            return nil
        }
    }


    /// Where the Dock's icons are: five around the hand, or seven when the hand has gone (two join in the
    /// middle). Kinds: trash, folder, then apps.
    private static let xs5: [CGFloat] = [17, 33, 91, 106, 121]
    private static let xs7: [CGFloat] = [17, 34.3, 51.7, 69, 86.3, 103.7, 121]
    private static let from5: [Int?] = [0, 1, nil, nil, 2, 3, 4]       // each of the seven: which of the five
    private static let kinds7 = [1, 0, 2, 2, 2, 2, 2]
    private static let heights: [CGFloat] = [13, 19, 15, 10, 17]
    private static let phases: [Double] = [0.0, 0.55, 0.25, 0.8, 0.4]
    /// The loop's own moment: hand, fill, hopping.
    private func loopScene(_ t: Double) -> (hand: CGFloat, fill: CGFloat, dance: CGFloat) {
        let hand = t < 3.0 ? 1 - HowToAnimation.ramp(t, 1.0, 1.3) : HowToAnimation.ramp(t, 3.15, 3.4)
        let fill = t < 3.0 ? HowToAnimation.ramp(t, 1.15, 1.65) : 1 - HowToAnimation.ramp(t, 3.75, 4.25)
        let dance = t < 3.0 ? HowToAnimation.ramp(t, 1.4, 1.7) : 1 - HowToAnimation.ramp(t, 3.75, 4.1)
        return (hand, fill, dance)
    }

    /// The piano scene: a little tune on the number keys, each key making its icon hop.
    private struct PianoMoment {
        var pressedDigit = -1, digitPress: CGFloat = 0
        var hopSlot = -1, hop: CGFloat = 0
    }
    private static let tune = [0, 2, 4, 6, 5, 3, 1, 3, 5, 4, 2, 0]
    private static func pianoMoment(_ q: Double) -> PianoMoment {
        var m = PianoMoment()
        let beat = 0.42
        let i = Int(q / beat)
        guard i < tune.count else { return m }                       // a short rest before it starts again
        let st = Double(i) * beat
        let x: Double = (q - st) / beat
        let h: Double = 4 * x * (1 - x)
        m.pressedDigit = tune[i]
        m.digitPress = q < st + 0.08 ? 1 : 1 - ramp(q, st + 0.08, st + 0.3)
        m.hopSlot = tune[i]
        m.hop = CGFloat(h) * 13
        return m
    }

    override func draw(_ dirtyRect: NSRect) {
        guard reveal > 0.01, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let now = CACurrentMediaTime()
        let lift = liftAt(now)

        // What the scene looks like now
        var handAlpha: CGFloat = 0, fill: CGFloat = 0, dance: CGFloat = 0, mix: CGFloat = 0
        var pointerAlpha: CGFloat = 0, pointerDrop: CGFloat = 0
        var keyAlpha = [CGFloat](repeating: 0, count: 7), rowAlpha: CGFloat = 0
        var moment = PianoMoment()
        let t = loopTime(now), p = now - modeStart
        func drop(_ d: Double) -> CGFloat {                       // falls in, a small overshoot, settles
            let e: Double = d - 1
            let settle: Double = 1 + 2.2 * e * e * e + 1.2 * e * e
            return CGFloat(1 - settle) * 26
        }
        switch mode {
        case .loop:
            let l = loopScene(t)
            handAlpha = l.hand; fill = l.fill; dance = l.dance
        case .toPiano:
            // Everything together, in the same half second as the menu grows: the hand goes, the Dock fills,
            // the apps join, the pointer comes down, the keys and their explanations appear (the keys with
            // just a breath between them, left to right).
            handAlpha = snap.hand * (1 - HowToAnimation.ramp(p, 0, 0.3))
            fill = snap.fill + (1 - snap.fill) * HowToAnimation.ramp(p, 0, 0.45)
            dance = snap.dance * (1 - HowToAnimation.ramp(p, 0, 0.3))
            mix = HowToAnimation.ramp(p, 0, 0.45)
            pointerAlpha = HowToAnimation.ramp(p, 0.05, 0.35)
            pointerDrop = drop(Double(HowToAnimation.ramp(p, 0.05, 0.55)))
            for i in 0..<7 {
                let a0: Double = 0.08 + 0.025 * Double(i)
                keyAlpha[i] = HowToAnimation.ramp(p, a0, a0 + 0.3)
            }
            rowAlpha = HowToAnimation.ramp(p, 0.1, 0.45)
        case .piano:
            fill = 1; mix = 1; pointerAlpha = 1; rowAlpha = 1
            keyAlpha = [CGFloat](repeating: 1, count: 7)
            moment = HowToAnimation.pianoMoment(p.truncatingRemainder(dividingBy: HowToAnimation.pianoPeriod))
        case .fromPiano:
            // Together too, as the menu shortens: the pointer, the keys and their explanations go, the two extra
            // apps leave and the hand comes back at once; then it swipes down and the liquid drains.
            pointerAlpha = 1 - HowToAnimation.ramp(p, 0, 0.25)
            pointerDrop = -18 * HowToAnimation.ramp(p, 0, 0.3)
            rowAlpha = 1 - HowToAnimation.ramp(p, 0, 0.25)
            for i in 0..<7 {
                let a0: Double = Double(6 - i) * 0.015
                keyAlpha[i] = 1 - HowToAnimation.ramp(p, a0, a0 + 0.25)
            }
            mix = 1 - HowToAnimation.ramp(p, 0, 0.4)
            handAlpha = HowToAnimation.ramp(p, 0.05, 0.35)
            fill = 1 - HowToAnimation.ramp(p, 0.55, 1.0)
        }

        // The separator line, at the top
        let top = bounds.height
        NSColor.separatorColor.withAlphaComponent(reveal).setFill()
        NSRect(x: 10, y: top - HowToAnimation.separatorRoom / 2 - 0.5, width: bounds.width - 20, height: 1).fill()
        // A 150 x 230 box (y from -144 to 86: just room above the highest hop, and below the keys room for the
        // piano button in the corner), fitted under it and revealed from the top.
        drawnWidth = bounds.width
        let full = NSSize(width: bounds.width, height: HowToAnimation.fullHeight - HowToAnimation.separatorRoom)
        let s = boxScale
        let box = NSAffineTransform()
        box.translateX(by: (full.width - 150 * s) / 2, yBy: top - HowToAnimation.separatorRoom - full.height + (full.height - 230 * s) / 2)
        box.scale(by: s)
        box.translateX(by: 0, yBy: 144)
        let ink = NSColor.labelColor.withAlphaComponent(0.85 * reveal)
        let lw: CGFloat = 1.3
        func boxed(_ p: NSBezierPath) -> NSBezierPath { p.transform(using: box as AffineTransform); return p }
        func toView(_ pt: NSPoint) -> NSPoint { (box as AffineTransform).transform(pt) }

        let dock = NSRect(x: 10, y: 46, width: 130, height: 22)
        let dockRadius: CGFloat = 6.5                            // like the Dock's own corners

        // The icons
        var shapes: [NSBezierPath] = [], details: [NSBezierPath] = [], alphas: [CGFloat] = []
        var centers: [CGFloat] = []
        for slot in 0..<7 {
            var x: CGFloat, scale: CGFloat = 1, hop: CGFloat = 0
            if let k = HowToAnimation.from5[slot] {
                x = HowToAnimation.xs5[k] + (HowToAnimation.xs7[slot] - HowToAnimation.xs5[k]) * mix
                let phase: Double = (t * 1.7 + HowToAnimation.phases[k]) * Double.pi
                let wave = CGFloat(abs(sin(phase)))
                hop = wave * HowToAnimation.heights[k] * dance
            } else {
                x = HowToAnimation.xs7[slot]
                scale = mix
            }
            if slot == moment.hopSlot { hop += moment.hop }
            centers.append(x + 6)
            guard scale > 0.04 else { continue }
            let r = NSRect(x: x, y: 51 + hop, width: 12, height: 12)
            let k = HowToAnimation.kinds7[slot]
            let shape = HowToAnimation.iconShape(k, r), detail = HowToAnimation.iconDetails(k, r)
            if scale < 1 {
                let sc = NSAffineTransform()
                sc.translateX(by: r.midX, yBy: r.midY); sc.scale(by: scale); sc.translateX(by: -r.midX, yBy: -r.midY)
                shape.transform(using: sc as AffineTransform)
                detail?.transform(using: sc as AffineTransform)
            }
            shapes.append(shape)
            if let d = detail { details.append(d) }
            alphas.append(scale)
        }

        let handT = NSAffineTransform()
        handT.translateX(by: HowToAnimation.handX, yBy: -12 + lift)
        let hand = HandDrawing.outline()
        hand.transform(using: handT as AffineTransform)
        hand.transform(using: box as AffineTransform)

        // The pointer, standing on the right end of the Dock
        let pointer = HowToAnimation.pointerPath(tip: NSPoint(x: 134, y: 56 + pointerDrop))
        pointer.transform(using: box as AffineTransform)

        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        if fill > 0.001 {
            NSGraphicsContext.saveGraphicsState()
            boxed(NSBezierPath(rect: NSRect(x: dock.minX, y: dock.minY, width: dock.width, height: dock.height * fill))).addClip()
            let body = NSBezierPath(roundedRect: dock, xRadius: dockRadius, yRadius: dockRadius)
            for p in shapes { body.append(p) }
            body.windingRule = .evenOdd
            let bodyV = boxed(body)
            ink.setFill(); bodyV.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        NSGraphicsContext.saveGraphicsState()
        let around = NSBezierPath(rect: bounds)
        for p in shapes { around.append(boxed(p.copy() as! NSBezierPath)) }
        around.windingRule = .evenOdd
        around.addClip()
        let outline = boxed(NSBezierPath(roundedRect: dock, xRadius: dockRadius, yRadius: dockRadius))
        ink.setStroke(); outline.lineWidth = lw; outline.stroke()
        NSGraphicsContext.restoreGraphicsState()
        for (i, p) in shapes.enumerated() {
            NSColor.labelColor.withAlphaComponent(0.85 * reveal * alphas[i]).setStroke()
            let b = boxed(p); b.lineWidth = lw; b.lineJoinStyle = .round; b.stroke()
        }
        ink.setStroke()
        for d in details { let b = boxed(d); b.lineWidth = lw * 0.9; b.lineCapStyle = .round; b.stroke() }

        // The touches' trail, like a hand pushed through snow
        if let swipe = swipeWindow(now), now >= swipe.0, now <= swipe.1 + 0.45 {
            let head = lift
            let tail = liftAt(max(swipe.0, now - 0.32))
            let fade = CGFloat(1 - max(0, now - swipe.1) / 0.45)
            let upward = head >= tail
            let tips: [(CGFloat, CGFloat)] = [(38.0 + HowToAnimation.handX, 66.7 - 12),
                                              (47.2 + HowToAnimation.handX, 72.0 - 12)]
            let rr: CGFloat = 8
            var bands: [NSBezierPath] = []
            for (tx, ty) in tips {
                let y0 = ty + min(head, tail), y1 = ty + max(head, tail)
                bands.append(boxed(NSBezierPath(roundedRect: NSRect(x: tx - rr, y: y0 - rr, width: 2 * rr,
                                                                     height: y1 - y0 + 2 * rr), xRadius: rr, yRadius: rr)))
            }
            let both = NSBezierPath()
            bands.forEach { both.append($0) }
            let c = NSColor.labelColor
            let span = both.bounds.insetBy(dx: -2, dy: -2)
            let angle: CGFloat = upward ? 90 : -90
            NSGraphicsContext.saveGraphicsState()
            both.addClip()
            NSGradient(colors: [c.withAlphaComponent(0), c.withAlphaComponent(0.30 * fade * reveal)],
                       atLocations: [0, 1], colorSpace: .sRGB)?.draw(in: span, angle: angle)
            NSGraphicsContext.restoreGraphicsState()
            for (i, band) in bands.enumerated() {
                NSGraphicsContext.saveGraphicsState()
                let outside = NSBezierPath(rect: bounds)
                outside.append(bands[1 - i])
                outside.windingRule = .evenOdd
                outside.addClip()
                let edge = NSBezierPath(cgPath: band.cgPath.copy(strokingWithWidth: 1.8, lineCap: .round,
                                                                  lineJoin: .round, miterLimit: 4))
                edge.addClip()
                NSGradient(colors: [c.withAlphaComponent(0), c.withAlphaComponent(0.9 * fade * reveal)],
                           atLocations: [0, 1], colorSpace: .sRGB)?.draw(in: span, angle: angle)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        // The hand and the pointer are in front of everything: cut them out
        ctx.setBlendMode(.destinationOut)
        if handAlpha > 0.01 { NSColor.black.withAlphaComponent(handAlpha).setFill(); hand.fill() }
        if pointerAlpha > 0.01 { NSColor.black.withAlphaComponent(pointerAlpha).setFill(); pointer.fill() }
        ctx.setBlendMode(.normal)
        ctx.endTransparencyLayer()

        if handAlpha > 0.01 {
            NSColor.labelColor.withAlphaComponent(0.85 * handAlpha * reveal).setStroke()
            hand.lineWidth = lw; hand.lineJoinStyle = .round; hand.stroke()
            let cr = HandDrawing.creases()
            cr.transform(using: handT as AffineTransform)
            cr.transform(using: box as AffineTransform)
            cr.lineWidth = lw; cr.lineCapStyle = .round; cr.stroke()
        }
        if pointerAlpha > 0.01 {
            NSColor.labelColor.withAlphaComponent(0.85 * pointerAlpha * reveal).setStroke()
            pointer.lineWidth = lw; pointer.lineJoinStyle = .round; pointer.stroke()
        }

        // The number keys under the Dock, one under each icon, appearing from left to right; under them,
        // R (record a loop) and delete (pause listening), + and minus (the volume) and [ and ] (another sound).
        func keycap(_ cap: NSRect, _ label: String, alpha: CGFloat, press: CGFloat) {
            let r = cap.offsetBy(dx: 0, dy: -1.2 * press)
            let path = boxed(NSBezierPath(roundedRect: r, xRadius: 2.4, yRadius: 2.4))
            let a = alpha * reveal
            if press > 0.01 { NSColor.labelColor.withAlphaComponent(0.25 * press * a).setFill(); path.fill() }
            NSColor.labelColor.withAlphaComponent(0.85 * a).setStroke()
            path.lineWidth = 1.1; path.stroke()
            let text = label as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 6.6 * s, weight: .semibold),
                                                        .foregroundColor: NSColor.labelColor.withAlphaComponent(0.85 * a)]
            let ls = text.size(withAttributes: attrs)
            let c = toView(NSPoint(x: r.midX, y: r.midY))
            text.draw(at: NSPoint(x: c.x - ls.width / 2, y: c.y - ls.height / 2), withAttributes: attrs)
        }
        var captionScale: CGFloat = 1
        func captionWidth(_ text: String) -> CGFloat {             // in box units (at the full size)
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 5.8 * s, weight: .medium)]
            return (text as NSString).size(withAttributes: attrs).width / max(0.01, s)
        }
        func caption(_ text: String, at x: CGFloat, y: CGFloat, alpha: CGFloat) {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 5.8 * s * captionScale, weight: .medium),
                                                        .foregroundColor: NSColor.secondaryLabelColor.withAlphaComponent(alpha * reveal)]
            let str = text as NSString
            let ls = str.size(withAttributes: attrs)
            let c = toView(NSPoint(x: x, y: y))
            str.draw(at: NSPoint(x: c.x, y: c.y - ls.height / 2), withAttributes: attrs)
        }
        for i in 0..<7 where keyAlpha[i] > 0.01 {
            keycap(NSRect(x: centers[i] - 5.5, y: 30, width: 11, height: 11), "\(i + 1)", alpha: keyAlpha[i],
                   press: i == moment.pressedDigit ? moment.digitPress : 0)
        }
        if rowAlpha > 0.01 {
            // The keys, as a list under the number keys: one line each, its keys and then what they do, the
            // captions all starting on one line (easy to run the eye down), set larger than before. First the
            // sound, then, after a small gap, the looper and the listening. The list sits in the middle.
            typealias Row = (keys: [(String, CGFloat)], text: String)
            let groups: [[Row]] = [
                [([("+", 11), ("\u{2212}", 11)], "volume"),
                 ([("[", 11), ("]", 11)], "sound"),
                 ([("O", 11), ("P", 11)], "instrument"),
                 ([("\\", 11)], "hold: hear the change")],
                [([("R", 11), ("1\u{2013}0", 19)], "record a loop"),
                 ([("R", 11)], "end recording"),
                 ([("R", 11)], "hold: clear loops")],
                [([("\u{232B}", 11)], "pause content impact")]]
            captionScale = 1.24                                        // (7.2 against the old 5.8)
            let keysRoom: CGFloat = 11 + 2 + 19 + 5                    // the widest set of keys, and a gap
            let widest = groups.joined().map { captionWidth($0.text) * captionScale }.max() ?? 0
            let x = max(8, (150 - keysRoom - widest) / 2)
            var y: CGFloat = 2
            for (gi, group) in groups.enumerated() {
                if gi == 2 { y -= 6 }                                  // the last one is of another kind: further apart
                for row in group {
                    var kx = x
                    for (label, w) in row.keys {
                        keycap(NSRect(x: kx, y: y, width: w, height: 11), label, alpha: rowAlpha, press: 0)
                        kx += w + 2
                    }
                    caption(row.text, at: x + keysRoom, y: y + 5.5, alpha: rowAlpha)
                    y -= 16
                }
                y -= 6
            }
        }

        drawButton()
    }

    /// The arrow pointer, as a line drawing, its tip at `tip` (box units).
    private static func pointerPath(tip: NSPoint) -> NSBezierPath {
        let pts: [(CGFloat, CGFloat)] = [(0, 0), (0, -15), (3.6, -11.6), (6.4, -17.6), (8.8, -16.5), (6.1, -10.7), (11, -10.7)]
        let p = NSBezierPath()
        for (i, q) in pts.enumerated() {
            let pt = NSPoint(x: tip.x + q.0 * 0.85, y: tip.y + q.1 * 0.85)
            if i == 0 { p.move(to: pt) } else { p.line(to: pt) }
        }
        p.close()
        return p
    }
}

enum AboutWindow {
    static func make() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 236),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.title = "About Docktave"

        let bg = NSVisualEffectView()
        bg.material = .underWindowBackground
        bg.blendingMode = .behindWindow
        bg.state = .active
        w.contentView = bg

        // the app's icon (Liquid Dock), from the bundle; large
        let art: NSImage = Bundle.main.image(forResource: "AppIcon") ?? NSApp.applicationIconImage
        let icon = NSImageView(image: art)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 112).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 112).isActive = true
        let name = NSTextField(labelWithString: "Docktave")
        name.font = .systemFont(ofSize: 17, weight: .semibold)
        let by = NSTextField(labelWithString: "a visualizer by Tomash")
        by.font = .systemFont(ofSize: 11)
        by.textColor = .secondaryLabelColor
        let ver = NSTextField(labelWithString: "Version: \(appVersion)")
        ver.font = .systemFont(ofSize: 11)
        ver.textColor = .tertiaryLabelColor

        let stack = NSStackView(views: [icon, name, by, ver])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 2
        stack.setCustomSpacing(4, after: icon)
        stack.setCustomSpacing(8, after: name)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: bg.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: bg.centerYAnchor, constant: 6),
        ])
        w.setContentSize(NSSize(width: 260, height: 236))
        return w
    }
}
