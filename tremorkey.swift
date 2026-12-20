// tremorkey: stand in for dead MacBook keys (space bar, brace...) by feeling their press through the chassis.
//
// Idea (borrowed from ds-kimi/keytremor, MIT, which reads keystrokes from the laptop's motion sensor):
//   * every key press shakes the chassis, and the SPU accelerometer/gyro feel it at ~800 Hz;
//   * the keyboard itself reports its key-downs through the HID idle counter ("HIDIdleTime");
//   * a working key therefore produces  impact + HID event;
//     the dead space bar produces       impact + NO HID event.
// So: an impact that no keyboard/pointer event explains, strong enough to match what you taught it
// during `calibrate`, while you are typing  ==>  post a Space key press.
//
// Sensor access follows keytremor's kt-imu / kt-hidtime helpers (themselves based on
// olvvier/apple-silicon-accelerometer and taigrr/apple-silicon-accelerometer, MIT).
//
// This tool runs in the foreground in your terminal, stores only a few numbers (the calibration),
// never records or sends what you type, and posts nothing except the Space key. Ctrl-C stops it.
//
// Build:  swiftc -O -swift-version 5 tremorkey.swift -o tremorkey
// Use:    ./tremorkey probe | calibrate | run [--dry-run] [--verbose]

import Foundation
import IOKit
import IOKit.hid
import CoreGraphics
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)

// MARK: - small helpers

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func nowNs() -> UInt64 { mach_absolute_time() * UInt64(timebase.numer) / UInt64(timebase.denom) }

func fail(_ s: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data(("tremorkey: " + s + "\n").utf8))
    exit(code)
}

func hex(_ kr: Int32) -> String { String(format: "0x%08x", UInt32(bitPattern: kr)) }

func percentile(_ v: [Double], _ p: Double) -> Double {
    guard !v.isEmpty else { return .nan }
    let s = v.sorted()
    let pos = p * Double(s.count - 1)
    let lo = Int(pos.rounded(.down)), hi = Int(pos.rounded(.up))
    return s[lo] + (s[hi] - s[lo]) * (pos - Double(lo))
}

func clamp(_ x: Double, _ lo: Double, _ hi: Double) -> Double { min(max(x, lo), hi) }
func fmt(_ x: Double, _ digits: Int = 4) -> String { x.isNaN ? "n/a" : String(format: "%.\(digits)f", x) }

// MARK: - calibration file

struct Calibration: Codable {
    var channel: String          // "accel" or "gyro": which sensor best tells your "space" from everything else
    var threshold: Double        // peak jerk on that channel that counts as a space press
    var candidate: Double        // accel jerk that starts tracking an impact
    var matchBeforeMs: Double    // a keyboard event up to this long before the impact explains it
    var matchAfterMs: Double     // ... or this long after it
    var windowMs: Double         // how long we measure an impact before deciding
    var separation: Double       // weakest dead-key press / strongest other impact (>1 is good)
    var createdAt: String
    var targets: [Target]        // the dead keys it can post, in the order they were calibrated
    var featureMode: String      // "abs" or "signed": which direction encoding told the keys apart best
    var classifyAccuracy: Double // leave-one-out accuracy of telling the targets apart (1.0 with one target)
    var samples: [Sample]?       // every calibration impact (strength and direction only, no typed text)
    var typedKeys: Int?          // keys typed in step 2, to turn stray impacts into a per-keystroke rate
    var method: String?          // "centroid" or "knn"
    var rejectsNoise: Bool?      // true if impacts shaped like a normal key's are rejected
    var rejectMode: String?      // encoding and classifier of that "dead key or normal key?" stage
    var rejectMethod: String?
}

/// Copy of the samples with every dead key merged into one class (0), for the "dead key or normal key?" stage.
func collapsed(_ smp: [Sample]) -> [Sample] {
    smp.map { Sample(label: $0.label >= 0 ? 0 : -1, peakA: $0.peakA, peakG: $0.peakG, extA: $0.extA, extG: $0.extG) }
}

struct Sample: Codable {
    var label: Int               // dead-key index, or -1 for an unexplained impact during normal typing
    var peakA: Double
    var peakG: Double
    var extA: [Double]
    var extG: [Double]
}

struct Target: Codable {
    var name: String
    var keyCode: UInt16
    var centroid: [Double]       // direction signature of this key's impacts (empty with a single target)
}

let configDir: URL = {
    if let d = ProcessInfo.processInfo.environment["TREMORKEY_CONFIG_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/tremorkey")
}()
let configFile = configDir.appendingPathComponent("calibration.json")

func loadCalibration() -> Calibration? {
    guard let d = try? Data(contentsOf: configFile) else { return nil }
    return try? JSONDecoder().decode(Calibration.self, from: d)
}

func saveCalibration(_ c: Calibration) {
    try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let d = try? enc.encode(c) { try? d.write(to: configFile) }
}

// MARK: - which dead key? (names, key codes, and telling them apart)

/// macOS virtual key codes for a US/ABC layout: a key *position*. Shift is carried over when posting,
/// so "{" and "[" are the same physical key.
let keyTable: [String: UInt16] = [
    "space": 49, "return": 36, "tab": 48, "delete": 51, "escape": 53,
    "[": 33, "{": 33, "]": 30, "}": 30, "\\": 42, "|": 42, "'": 39, "\"": 39, ";": 41, ":": 41,
    "comma": 43, "<": 43, ".": 47, ">": 47, "/": 44, "?": 44, "-": 27, "_": 27, "=": 24, "+": 24, "`": 50, "~": 50,
    "1": 18, "!": 18, "2": 19, "@": 19, "3": 20, "#": 20, "4": 21, "$": 21, "5": 23, "%": 23, "6": 22, "^": 22,
    "7": 26, "&": 26, "8": 28, "*": 28, "9": 25, "(": 25, "0": 29, ")": 29,
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
]

/// A key named by its shifted character ("{", "?", "A"...) is wanted only with Shift held.
func shiftOnly(_ name: String) -> Bool {
    let shifted: Set<String> = ["{", "}", "|", "\"", ":", "<", ">", "?", "_", "+", "~", "!", "@", "#", "$", "%", "^", "&", "*", "(", ")"]
    return shifted.contains(name) || (name.count == 1 && name.lowercased() != name)
}

func parseKeys(_ spec: String) -> [(name: String, code: UInt16)] {
    var out: [(name: String, code: UInt16)] = []
    for raw in spec.split(separator: ",", omittingEmptySubsequences: true) {
        let tok = raw.trimmingCharacters(in: .whitespaces)
        if tok.hasPrefix("kc:"), let n = UInt16(tok.dropFirst(3)) { out.append((tok, n)); continue }
        guard let code = keyTable[tok.lowercased()] else {
            fail("unknown key \"\(tok)\". Use space, a character such as [ or {, a letter or digit, \"comma\", or kc:NN (a macOS virtual key code)")
        }
        if out.contains(where: { $0.code == code }) {
            fail("\"\(tok)\" is the same physical key as an earlier one (Shift is carried over automatically, so list it once)")
        }
        out.append((tok, code))
    }
    if out.isEmpty { fail("no keys given") }
    return out
}

/// Unit-length direction of a 3-axis vector (optionally ignoring sign).
func dirVector(_ v: [Double], absolute: Bool) -> [Double] {
    let w = absolute ? v.map { abs($0) } : v
    let n = w.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return n > 0 ? w.map { $0 / n } : w
}

/// How an impact is spread over the accelerometer axes and the gyro axes: a rough "where on the chassis" signature.
func encode(_ i: Impact, mode: String) -> [Double] {
    let a = mode == "abs"
    return dirVector(i.extA, absolute: a) + dirVector(i.extG, absolute: a)
}

func cosine(_ a: [Double], _ b: [Double]) -> Double {
    var d = 0.0, na = 0.0, nb = 0.0
    for k in 0..<min(a.count, b.count) { d += a[k] * b[k]; na += a[k] * a[k]; nb += b[k] * b[k] }
    return na > 0 && nb > 0 ? d / (na.squareRoot() * nb.squareRoot()) : 0
}

func meanVector(_ vs: [[Double]]) -> [Double] {
    guard let f = vs.first else { return [] }
    var m = [Double](repeating: 0, count: f.count)
    for v in vs { for k in 0..<m.count { m[k] += v[k] } }
    return m.map { $0 / Double(vs.count) }
}

func nearestCentroid(_ f: [Double], _ cents: [[Double]]) -> Int {
    var best = 0, bs = -Double.infinity
    for (i, c) in cents.enumerated() {
        let s = cosine(f, c)
        if s > bs { bs = s; best = i }
    }
    return best
}

/// Leave-one-out accuracy of nearest-centroid classification. groups[k] = encoded impacts of key k.
func looAccuracy(_ groups: [[[Double]]]) -> Double {
    var ok = 0, n = 0
    for (g, members) in groups.enumerated() where members.count >= 2 {
        for (i, f) in members.enumerated() {
            var cents: [[Double]] = []
            for (h, other) in groups.enumerated() {
                var m = other
                if h == g { m.remove(at: i) }
                cents.append(meanVector(m))
            }
            if nearestCentroid(f, cents) == g { ok += 1 }
            n += 1
        }
    }
    return n > 0 ? Double(ok) / Double(n) : 0
}

// MARK: - rejecting normal-key impacts, and picking the threshold

func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))%" }

func encodeAxes(_ a: [Double], _ g: [Double], mode: String) -> [Double] {
    let abs = mode == "abs"
    return dirVector(a, absolute: abs) + dirVector(g, absolute: abs)
}

/// Classifies an impact's direction signature as one of the dead keys (0, 1, ...) or as an ordinary
/// key's vibration (-1), from the impacts recorded during calibration.
struct Classifier {
    let mode: String
    let method: String           // "centroid" (nearest class mean) or "knn" (3 nearest samples)
    let feats: [[Double]]
    let labels: [Int]

    init(samples: [Sample], mode: String, method: String) {
        self.mode = mode
        self.method = method
        feats = samples.map { encodeAxes($0.extA, $0.extG, mode: mode) }
        labels = samples.map { $0.label }
    }

    /// `skip` leaves one sample out (leave-one-out testing); `allowed` limits which labels may be returned.
    func predict(_ f: [Double], skip: Int = -1, allowed: (Int) -> Bool = { _ in true }) -> Int {
        if method == "knn" {
            var sims: [(sim: Double, label: Int)] = []
            for (i, g) in feats.enumerated() where i != skip && allowed(labels[i]) { sims.append((cosine(f, g), labels[i])) }
            sims.sort { $0.sim > $1.sim }
            let top = sims.prefix(3)
            var votes: [Int: Int] = [:]
            for t in top { votes[t.label, default: 0] += 1 }
            let most = votes.values.max() ?? 0
            let winners = Set(votes.filter { $0.value == most }.map { $0.key })
            return top.first { winners.contains($0.label) }?.label ?? 0     // a tie goes to the closest sample
        }
        var groups: [Int: [[Double]]] = [:]
        for (i, g) in feats.enumerated() where i != skip && allowed(labels[i]) { groups[labels[i], default: []].append(g) }
        var best = 0, bs = -Double.infinity
        for (l, members) in groups.sorted(by: { $0.key < $1.key }) {
            let s = cosine(f, meanVector(members))
            if s > bs { bs = s; best = l }
        }
        return best
    }

    func loo() -> [Int] { feats.indices.map { predict(feats[$0], skip: $0) } }
}

struct TradeOff { let thr: Double; let recall: Double; let strayPer100: Double; let cost: Double }

// What the threshold trades off, per 100 keys typed: dead-key presses missed against stray keys typed.
let deadPer100Keys = 15.0   // roughly how often a dead key comes up (space is about 1 key in 6)
let strayCost = 2.0         // a stray key costs about twice a missed one (notice it, then delete it)

/// For each sensible threshold: share of dead-key presses caught (strong enough and not rejected as a
/// normal key), and stray keys per 100 typed (normal-typing impacts strong enough and not rejected).
func tradeOffs(scores: [Double], labels: [Int], pred: [Int], typed: Int, floor: Double) -> [TradeOff] {
    let dead = scores.indices.filter { labels[$0] >= 0 }
    let noise = scores.indices.filter { labels[$0] < 0 }
    guard !dead.isEmpty else { return [] }
    let sorted = Array(Set(scores)).sorted()
    var cands = [floor]
    for i in 0..<(sorted.count - 1) {
        let mid = (sorted[i] + sorted[i + 1]) / 2       // halfway between two observed strengths
        if mid > floor { cands.append(mid) }
    }
    return cands.map { thr in
        let caught = dead.filter { scores[$0] >= thr && pred[$0] >= 0 }.count
        let stray = noise.filter { scores[$0] >= thr && pred[$0] >= 0 }.count
        let recall = Double(caught) / Double(dead.count)
        let per100 = Double(stray) / Double(max(typed, 1)) * 100
        return TradeOff(thr: thr, recall: recall, strayPer100: per100,
                        cost: deadPer100Keys * (1 - recall) + strayCost * per100)
    }
}

func bestTradeOff(_ t: [TradeOff]) -> TradeOff? { t.min { ($0.cost, $0.thr) < ($1.cost, $1.thr) } }

// MARK: - SPU motion sensors (accelerometer / gyroscope)

let kPageVendor = 0xFF00
let kUsageAccel = 3
let kUsageGyro = 9
let kReportLen = 22
let kDataOffset = 6
let kBufSize = 4096

func intProp(_ svc: io_service_t, _ key: String) -> Int? {
    guard let ref = IORegistryEntryCreateCFProperty(svc, key as CFString, kCFAllocatorDefault, 0) else { return nil }
    return (ref.takeRetainedValue() as? NSNumber)?.intValue
}

func services(_ name: String) -> [io_service_t] {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &it) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(it) }
    var out: [io_service_t] = []
    while case let s = IOIteratorNext(it), s != 0 { out.append(s) }
    return out
}

/// Ask the SPU drivers to start reporting at ~1 kHz.
func wakeDrivers() {
    for svc in services("AppleSPUHIDDriver") {
        for (k, v) in [("SensorPropertyReportingState", Int32(1)), ("SensorPropertyPowerState", 1), ("ReportInterval", 1000)] {
            _ = IORegistryEntrySetCFProperty(svc, k as CFString, NSNumber(value: v))
        }
        IOObjectRelease(svc)
    }
}

func findSensor(usage: Int) -> io_service_t? {
    var found: io_service_t?
    for svc in services("AppleSPUHIDDevice") {
        if found == nil && intProp(svc, "PrimaryUsagePage") == kPageVendor && intProp(svc, "PrimaryUsage") == usage {
            found = svc
        } else {
            IOObjectRelease(svc)
        }
    }
    return found
}

final class SensorStream {
    let usage: Int
    var handler: (UInt64, Double, Double, Double) -> Void = { _, _, _, _ in }
    private var device: IOHIDDevice?
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: kBufSize)

    init(usage: Int) { self.usage = usage }

    /// Returns an error message, or nil when streaming has started on the main run loop.
    func start() -> String? {
        wakeDrivers()
        guard let svc = findSensor(usage: usage) else { return "sensor not found" }
        defer { IOObjectRelease(svc) }
        guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, svc) else { return "cannot create HID device" }
        let kr = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        guard kr == kIOReturnSuccess else { return "open failed kr=\(hex(kr))" }
        device = dev
        let cb: IOHIDReportCallback = { ctx, _, _, _, _, report, length in
            guard let ctx = ctx, length == kReportLen else { return }
            Unmanaged<SensorStream>.fromOpaque(ctx).takeUnretainedValue().deliver(report)
        }
        IOHIDDeviceRegisterInputReportCallback(dev, buf, kBufSize, cb, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        return nil
    }

    fileprivate func deliver(_ report: UnsafePointer<UInt8>) {
        let t = nowNs()
        let raw = UnsafeRawPointer(report)
        let x = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: kDataOffset, as: Int32.self))
        let y = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: kDataOffset + 4, as: Int32.self))
        let z = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: kDataOffset + 8, as: Int32.self))
        handler(t, Double(x) / 65536, Double(y) / 65536, Double(z) / 65536)   // Q16: g or deg/s
    }
}

// MARK: - keyboard / pointer timing without any permission prompt (HIDIdleTime)

enum HIDKind { case key, keyUp, pointer }
struct HIDEvent { let t: UInt64; let kind: HIDKind }

let kPointerTypes: [CGEventType] = [
    .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .mouseMoved,
    .leftMouseDragged, .rightMouseDragged, .scrollWheel, .otherMouseDown, .otherMouseUp,
    .otherMouseDragged, .tabletPointer,
]

final class HIDWatcher {
    private let lock = NSLock()
    private var events: [HIDEvent] = []
    private var _lastKeyDown: UInt64 = 0
    private var _keyCount = 0
    private var _suppressFrom: UInt64 = 0
    private var _suppressTo: UInt64 = 0

    var lastKeyDown: UInt64 { lock.lock(); defer { lock.unlock() }; return _lastKeyDown }
    var keyCount: Int { lock.lock(); defer { lock.unlock() }; return _keyCount }

    /// Ignore HID events caused by our own injected Space key.
    func suppress(from: UInt64, to: UInt64) { lock.lock(); _suppressFrom = from; _suppressTo = to; lock.unlock() }

    /// (onset - event time) in ms, for every key-down / pointer event within `radiusMs` of `onset`.
    func deltas(around onset: UInt64, radiusMs: Double) -> [Double] {
        lock.lock(); defer { lock.unlock() }
        var out: [Double] = []
        for e in events where e.kind != .keyUp {
            let d = (Double(onset) - Double(e.t)) / 1e6
            if abs(d) <= radiusMs { out.append(d) }
        }
        return out
    }

    func start() {
        let t = Thread { [self] in loop() }
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func readIdle(_ svc: io_service_t) -> Int64? {
        guard let ref = IORegistryEntryCreateCFProperty(svc, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0) else { return nil }
        return (ref.takeRetainedValue() as? NSNumber)?.int64Value
    }

    private func since(_ type: CGEventType) -> Double {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
    }

    private func loop() {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard svc != 0, var prev = readIdle(svc) else { fail("HIDIdleTime is not readable") }
        while true {
            if let cur = readIdle(svc) {
                if cur < prev {
                    let now = nowNs()
                    let t = now &- UInt64(max(0, cur))
                    record(t)
                }
                prev = cur
            }
            usleep(400)
        }
    }

    private func record(_ t: UInt64) {
        // Which kind of event was this reset? The type that happened most recently.
        let down = since(.keyDown), flags = since(.flagsChanged), up = since(.keyUp)
        var ptr = Double.greatestFiniteMagnitude
        for ty in kPointerTypes { ptr = min(ptr, since(ty)) }
        let keyish = min(down, flags)
        let kind: HIDKind = (keyish <= up && keyish <= ptr) ? .key : (up <= ptr ? .keyUp : .pointer)

        lock.lock(); defer { lock.unlock() }
        if t >= _suppressFrom && t <= _suppressTo { return }
        events.append(HIDEvent(t: t, kind: kind))
        let cutoff = t &- 2_000_000_000
        if let first = events.firstIndex(where: { $0.t >= cutoff }), first > 0 { events.removeFirst(first) }
        if kind == .key { _lastKeyDown = t; _keyCount += 1 }
    }
}

// MARK: - impact detector

struct Impact {
    let onset: UInt64
    let peakA: Double        // peak accelerometer jerk (g per sample) during the window
    let peakG: Double        // peak gyro jerk (deg/s per sample) during the window
    let extA: [Double]       // per axis, the jerk component with the largest size (signed): accelerometer
    let extG: [Double]       // same for the gyroscope
    let deltas: [Double]     // onset - HID event time (ms) for nearby key/pointer events
}

final class Detector {
    var candidate = Double.infinity
    var windowNs: UInt64 = 12_000_000
    var refractoryIgnoredNs: UInt64 = 40_000_000
    var refractoryActedNs: UInt64 = 120_000_000
    var onImpact: ((Impact) -> Bool)?        // return true if we acted on it (longer refractory)
    var onAccelJerk: ((Double) -> Void)?
    var onGyroJerk: ((Double) -> Void)?
    let hid: HIDWatcher

    private var prevA: (Double, Double, Double)?
    private var prevG: (Double, Double, Double)?
    private var gyroRing: [(t: UInt64, mag: Double, d: [Double])] = []
    private var tracking = false
    private var onset: UInt64 = 0
    private var peakA = 0.0, peakG = 0.0
    private var extA = [0.0, 0.0, 0.0], extG = [0.0, 0.0, 0.0]
    private var refractoryUntil: UInt64 = 0

    init(hid: HIDWatcher) { self.hid = hid }

    private func norm(_ d: [Double]) -> Double { (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).squareRoot() }

    private func fold(_ ext: inout [Double], _ d: [Double]) {
        for i in 0..<3 where abs(d[i]) > abs(ext[i]) { ext[i] = d[i] }
    }

    func accel(_ t: UInt64, _ x: Double, _ y: Double, _ z: Double) {
        defer { prevA = (x, y, z) }
        guard let p = prevA else { return }
        let d = [x - p.0, y - p.1, z - p.2]
        let j = norm(d)
        onAccelJerk?(j)
        if tracking {
            peakA = max(peakA, j)
            fold(&extA, d)
            if t >= onset &+ windowNs { finish(t) }
        } else if j >= candidate && t >= refractoryUntil {
            tracking = true
            onset = t
            peakA = j
            extA = d
            peakG = 0
            extG = [0, 0, 0]
            for g in gyroRing where t &- g.t < 8_000_000 {      // the gyro may have started a hair earlier
                peakG = max(peakG, g.mag)
                fold(&extG, g.d)
            }
        }
    }

    func gyro(_ t: UInt64, _ x: Double, _ y: Double, _ z: Double) {
        defer { prevG = (x, y, z) }
        guard let p = prevG else { return }
        let d = [x - p.0, y - p.1, z - p.2]
        let j = norm(d)
        onGyroJerk?(j)
        gyroRing.append((t, j, d))
        if gyroRing.count > 32 { gyroRing.removeFirst(gyroRing.count - 32) }
        if tracking {
            peakG = max(peakG, j)
            fold(&extG, d)
        }
    }

    private func finish(_ t: UInt64) {
        tracking = false
        let imp = Impact(onset: onset, peakA: peakA, peakG: peakG, extA: extA, extG: extG,
                         deltas: hid.deltas(around: onset, radiusMs: 80))
        let acted = onImpact?(imp) ?? false
        refractoryUntil = t &+ (acted ? refractoryActedNs : refractoryIgnoredNs)
    }
}

// MARK: - terminal helpers

var savedTermios = termios()
var ttyQuiet = false

func setQuietTTY(_ on: Bool) {
    if on {
        guard isatty(STDIN_FILENO) != 0, tcgetattr(STDIN_FILENO, &savedTermios) == 0 else { return }
        var t = savedTermios
        t.c_lflag &= ~tcflag_t(ECHO | ICANON)
        withUnsafeMutableBytes(of: &t.c_cc) { p in
            p[Int(VMIN)] = 0
            p[Int(VTIME)] = 0
        }
        tcsetattr(STDIN_FILENO, TCSANOW, &t)
        ttyQuiet = true
    } else if ttyQuiet {
        var b = [UInt8](repeating: 0, count: 256)
        while read(STDIN_FILENO, &b, 256) > 0 {}      // throw away whatever was typed during the phase
        tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios)
        ttyQuiet = false
    }
}

func installSigint(_ extra: @escaping () -> Void = {}) -> DispatchSourceSignal {
    signal(SIGINT, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    src.setEventHandler { setQuietTTY(false); extra(); print("\nstopped."); exit(130) }
    src.resume()
    return src
}

func spin(seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { _ = CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.05, false) }
}

func axTrusted(prompt: Bool) -> Bool {
    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
}

// MARK: - session setup shared by calibrate / run

struct Session {
    let hid = HIDWatcher()
    let detector: Detector
    let accel = SensorStream(usage: kUsageAccel)
    let gyro = SensorStream(usage: kUsageGyro)
    var hasGyro = false

    init() { detector = Detector(hid: hid) }

    mutating func start() {
        hid.start()
        if let e = accel.start() { fail("accelerometer: \(e). This Mac may not expose the SPU motion sensor.") }
        let d = detector
        accel.handler = { t, x, y, z in d.accel(t, x, y, z) }
        if gyro.start() == nil {
            hasGyro = true
            gyro.handler = { t, x, y, z in d.gyro(t, x, y, z) }
        }
    }
}

// MARK: - probe

func cmdProbe() {
    print("uid=\(getuid())")
    wakeDrivers()
    for (name, usage) in [("accelerometer", kUsageAccel), ("gyroscope", kUsageGyro)] {
        guard let svc = findSensor(usage: usage) else { print("\(name): not found"); continue }
        defer { IOObjectRelease(svc) }
        guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, svc) else { print("\(name): found, cannot create"); continue }
        let kr = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        print("\(name): found, open \(kr == kIOReturnSuccess ? "ok" : "FAILED \(hex(kr))")")
        if kr == kIOReturnSuccess { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)) }
    }
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
    if svc != 0, let ref = IORegistryEntryCreateCFProperty(svc, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0),
       let v = (ref.takeRetainedValue() as? NSNumber)?.int64Value {
        print("HIDIdleTime: readable (\(String(format: "%.2f", Double(v) / 1e9)) s since last input)")
    } else {
        print("HIDIdleTime: NOT readable")
    }
    // sample rate
    var s = Session()
    var nA = 0, nG = 0
    s.start()
    s.accel.handler = { _, _, _, _ in nA += 1 }
    if s.hasGyro { s.gyro.handler = { _, _, _, _ in nG += 1 } }
    spin(seconds: 1.0)
    print("accelerometer rate: \(nA) Hz, gyroscope rate: \(nG) Hz")
    print("Accessibility permission (needed to post the Space key): \(axTrusted(prompt: false) ? "granted" : "NOT granted to this terminal app")")
    print("calibration: \(loadCalibration() != nil ? "found at \(configFile.path)" : "none yet, run `tremorkey calibrate`")")
}

// MARK: - calibrate

struct Obs { let impact: Impact; let phase: Int }

func cmdCalibrate(keys: [(name: String, code: UInt16)]) {
    guard isatty(STDIN_FILENO) != 0 else { fail("calibrate is interactive: run it in a terminal") }
    var s = Session()
    s.start()
    let sigSrc = installSigint()
    _ = sigSrc

    let multi = keys.count > 1
    let total = 2 + keys.count
    let windowMs = multi ? 20.0 : 12.0       // a longer look at each impact helps tell keys apart
    s.detector.windowNs = UInt64(windowMs * 1e6)

    print("""

    tremorkey calibration (a few minutes). Nothing you type is stored, only a few numbers.
    Dead key(s) to learn: \(keys.map { $0.name }.joined(separator: ", "))
    Keep the laptop on the surface you normally use it on (desk or lap).
    """)

    // Phase 0: quiet baseline
    print("\n1/\(total)  Hands off the keyboard and trackpad for 4 seconds. Press Return to start.")
    _ = readLine()
    var quietA: [Double] = []
    s.detector.onAccelJerk = { quietA.append($0) }
    spin(seconds: 4)
    s.detector.onAccelJerk = nil
    guard quietA.count > 500 else { fail("the accelerometer delivered only \(quietA.count) samples in 4 s; cannot continue") }
    let q999 = percentile(quietA, 0.999)
    // floor 3 mg, cap 6 mg: a noisy baseline (hand resting on the laptop) must not hide light taps
    let candidate = clamp(q999 * 5, 0.003, 0.006)
    print("     baseline noise (99.9th percentile jerk): \(fmt(q999, 5)) g, impact trigger set to \(fmt(candidate, 5)) g")
    s.detector.candidate = candidate

    var obs: [Obs] = []
    var phase = 1
    s.detector.onImpact = { imp in
        obs.append(Obs(impact: imp, phase: phase))
        let tag = phase == 1 ? "typing" : keys[phase - 2].name
        print("     [\(tag)] impact  accel \(fmt(imp.peakA, 4))  gyro \(fmt(imp.peakG, 3))")
        return false
    }

    // Phase 1: normal typing
    print("""

    2/\(total)  Type normal text for about 20 seconds (anything, at your usual speed).
         Don't press the dead key(s). It stops after 80 keys or 30 seconds. Press Return to start.
    """)
    _ = readLine()
    phase = 1
    setQuietTTY(true)
    let startKeys = s.hid.keyCount
    let t0 = Date()
    while Date().timeIntervalSince(t0) < 30 && s.hid.keyCount - startKeys < 80 { spin(seconds: 0.1) }
    spin(seconds: 0.3)
    setQuietTTY(false)
    let typed = s.hid.keyCount - startKeys
    print("     saw \(typed) key presses")
    if typed < 20 { print("     (that is few; the result will be rough. Re-run if the numbers below look poor.)") }

    // One phase per dead key
    for (k, key) in keys.enumerated() {
        phase = 2 + k
        let me = phase
        print("""

        \(3 + k)/\(total)  Now press the dead "\(key.name)" key 20 times, about once a second, the way you'd press it while typing.
             (If it is physically stuck, tap the chassis in one consistent spot instead. The tool learns whatever you do here.\(multi ? " Use a different spot for each key." : ""))
             Press Return to start; it stops after 20 detected presses or 40 seconds.
        """)
        _ = readLine()
        setQuietTTY(true)
        let tk = Date()
        func unexplained() -> Int { obs.filter { $0.phase == me && !$0.impact.deltas.contains { $0 >= -8 && $0 <= 25 } }.count }
        while Date().timeIntervalSince(tk) < 40 && unexplained() < 20 { spin(seconds: 0.1) }
        spin(seconds: 0.4)
        setQuietTTY(false)
    }

    // Window from phase 1: how long after a real key-down does the chassis impact appear?
    let p1 = obs.filter { $0.phase == 1 }
    var nearest: [Double] = []
    for o in p1 {
        let near = o.impact.deltas.filter { $0 >= -30 && $0 <= 45 }
        if let d = near.min(by: { abs($0) < abs($1) }) { nearest.append(d) }
    }
    var before = 25.0, after = 8.0
    if nearest.count >= 15 {
        before = clamp(percentile(nearest, 0.90) + 6, 15, 45)
        after = clamp(-percentile(nearest, 0.10) + 6, 4, 15)
        print("\n     impact appears \(fmt(percentile(nearest, 0.10), 1))..\(fmt(percentile(nearest, 0.90), 1)) ms after a key-down (median \(fmt(percentile(nearest, 0.5), 1)) ms)")
    }
    func matched(_ i: Impact) -> Bool { i.deltas.contains { $0 >= -after && $0 <= before } }

    let noise = obs.filter { !matched($0.impact) && $0.phase == 1 }.map { $0.impact }      // releases, rustle...
    print("\nresults\n      phase 1 impacts the keyboard did not explain (key releases etc.): \(noise.count)")

    var perKey: [[Impact]] = []
    var tooFew: [String] = []
    for (k, key) in keys.enumerated() {
        let all = obs.filter { $0.phase == 2 + k }
        let un = all.filter { !matched($0.impact) }.map { $0.impact }
        perKey.append(un)
        print("      \"\(key.name)\": \(un.count) presses the keyboard did NOT explain (the dead key), \(all.count - un.count) it did explain")
        if all.count - un.count > un.count && all.count >= 5 {
            print("        ^ the keyboard saw most presses of \"\(key.name)\", so that key may actually still work")
        }
        if un.count < 5 { tooFew.append(key.name) }
    }
    guard tooFew.isEmpty else {
        print("""

          Too few presses detected for: \(tooFew.joined(separator: ", ")). Possible reasons:
            - the press makes almost no vibration (try pressing harder, or tap the chassis instead);
            - that key still sends something to macOS (then it is not dead, or a plain key remap is the better fix).
          Nothing was saved.
          """)
        exit(2)
    }

    // Every calibration impact, as strength + direction only: dead-key presses (label = key index) and
    // impacts during normal typing that the keyboard did not explain (label -1: key releases, rustle...).
    var samples: [Sample] = []
    for (k, imps) in perKey.enumerated() {
        for i in imps { samples.append(Sample(label: k, peakA: i.peakA, peakG: i.peakG, extA: i.extA, extG: i.extG)) }
    }
    for i in noise { samples.append(Sample(label: -1, peakA: i.peakA, peakG: i.peakG, extA: i.extA, extG: i.extG)) }
    let deadIdx = samples.indices.filter { samples[$0].label >= 0 }
    let noiseIdx = samples.indices.filter { samples[$0].label < 0 }
    let useReject = noiseIdx.count >= 3                 // enough normal-typing impacts to learn their shape

    // Which direction encoding and classifier work best (leave-one-out)? Chosen separately with and without
    // a "normal key" class, so rejecting strays never costs accuracy on telling the dead keys apart.
    func bestCombo(_ fit: [Sample]) -> (mode: String, method: String, pred: [Int]) {
        var best = (mode: "abs", method: "centroid", pred: fit.map { _ in 0 })
        var bestAcc = -1.0
        for m in ["abs", "signed"] {
            for meth in ["centroid", "knn"] {
                let p = Classifier(samples: fit, mode: m, method: meth).loo()
                var perClass: [Int: (ok: Int, n: Int)] = [:]
                for (q, smp) in zip(p, fit) {
                    let c = perClass[smp.label] ?? (0, 0)
                    perClass[smp.label] = (c.ok + (q == smp.label ? 1 : 0), c.n + 1)
                }
                let acc = perClass.values.map { Double($0.ok) / Double($0.n) }.reduce(0, +) / Double(max(perClass.count, 1))
                if acc > bestAcc { bestAcc = acc; best = (m, meth, p) }
            }
        }
        return best
    }
    let deadSamples = Array(samples.prefix(deadIdx.count))
    // Without rejection: a classifier over the dead keys only; a stray impact always passes as some dead key.
    var plain = (mode: "abs", method: "centroid", pred: samples.map { _ in 0 })
    if multi {
        let c = bestCombo(deadSamples)
        let clf = Classifier(samples: deadSamples, mode: c.mode, method: c.method)
        var p = samples.map { _ in 0 }
        for i in c.pred.indices { p[i] = c.pred[i] }
        for i in noiseIdx { p[i] = clf.predict(encodeAxes(samples[i].extA, samples[i].extG, mode: c.mode)) }
        plain = (c.mode, c.method, p)
    }
    // With rejection: impacts from normal typing are a class of their own (-1).
    // With rejection: first "dead key or normal key?" (its own classifier), then "which dead key?" as above.
    let rejectCombo = useReject ? bestCombo(collapsed(samples)) : nil
    let pred = samples.indices.map { i in (rejectCombo?.pred[i] ?? 0) < 0 ? -1 : plain.pred[i] }
    let predPlain = plain.pred
    func keyAccuracy(_ p: [Int]) -> Double {
        let acc = deadIdx.filter { p[$0] >= 0 }
        return acc.isEmpty ? 0 : Double(acc.filter { p[$0] == samples[$0].label }.count) / Double(acc.count)
    }
    if useReject {
        let rejected = Double(noiseIdx.filter { pred[$0] < 0 }.count) / Double(noiseIdx.count)
        let lost = Double(deadIdx.filter { pred[$0] < 0 }.count) / Double(deadIdx.count)
        print("      normal-typing impacts recognised by their shape and ignored: \(pct(rejected)); dead-key presses mistaken for them: \(pct(lost))")
    } else {
        print("      (fewer than 3 stray impacts while typing, so their shape is not learned; strength alone decides)")
    }

    // Threshold: weigh missed presses against stray keys, per channel, and keep the cheaper channel.
    var bestChan = "accel"
    var chosen: TradeOff?
    var chosenTable: [TradeOff] = []
    var chosenReject = false
    let variants: [(reject: Bool, p: [Int])] = useReject ? [(true, pred), (false, predPlain)] : [(false, predPlain)]
    for ch in (s.hasGyro ? ["accel", "gyro"] : ["accel"]) {
        let sc = samples.map { ch == "gyro" ? $0.peakG : $0.peakA }
        for v in variants {
            let table = tradeOffs(scores: sc, labels: samples.map { $0.label }, pred: v.p, typed: typed,
                                  floor: ch == "accel" ? candidate : 0)
            guard let b = bestTradeOff(table) else { continue }
            print("      \(ch)\(v.reject ? " + shape rejection" : ""): best threshold \(fmt(b.thr)) catches \(pct(b.recall)) of dead-key presses, about \(fmt(b.strayPer100, 1)) stray keys per 100 typed")
            if chosen == nil || b.cost < chosen!.cost { chosen = b; bestChan = ch; chosenTable = table; chosenReject = v.reject }
        }
    }
    guard let pick = chosen else { fail("could not pick a threshold") }
    let keyAcc = keyAccuracy(chosenReject ? pred : predPlain)
    let mode = plain.mode
    let method = plain.method
    if multi {
        print("      telling \(keys.map { $0.name }.joined(separator: " / ")) apart (\(method), \(mode) features, leave-one-out): \(pct(keyAcc))")
    }
    if useReject && !chosenReject { print("      shape rejection not used: here it would cost more presses than it saves") }
    let zeroStray = chosenTable.filter { $0.strayPer100 == 0 }.min { $0.thr < $1.thr }
    let catch90 = chosenTable.filter { $0.recall >= 0.9 }.max { $0.thr < $1.thr }
    var others: [String] = []
    if let z = zeroStray, z.thr != pick.thr { others.append("--threshold \(fmt(z.thr))  no strays seen, catches \(pct(z.recall))") }
    if let c = catch90, c.thr != pick.thr, c.thr != zeroStray?.thr {
        others.append("--threshold \(fmt(c.thr))  catches \(pct(c.recall)), about \(fmt(c.strayPer100, 1)) strays per 100 keys")
    }

    let chScore = { (i: Int) -> Double in bestChan == "gyro" ? samples[i].peakG : samples[i].peakA }
    let deadLow = percentile(deadIdx.map(chScore), 0.10)
    let noiseHigh = noiseIdx.isEmpty ? 0 : percentile(noiseIdx.map(chScore), 0.99)
    var targets = keys.map { Target(name: $0.name, keyCode: $0.code, centroid: []) }
    for k in keys.indices {
        targets[k].centroid = meanVector(samples.filter { $0.label == k }.map { encodeAxes($0.extA, $0.extG, mode: mode) })
    }

    let cal = Calibration(channel: bestChan, threshold: pick.thr, candidate: candidate,
                          matchBeforeMs: before, matchAfterMs: after, windowMs: windowMs,
                          separation: noiseHigh > 0 ? deadLow / noiseHigh : 99,
                          createdAt: ISO8601DateFormatter().string(from: Date()),
                          targets: targets, featureMode: mode, classifyAccuracy: multi ? keyAcc : 1.0,
                          samples: samples, typedKeys: typed, method: method, rejectsNoise: chosenReject,
                          rejectMode: chosenReject ? rejectCombo?.mode : nil, rejectMethod: chosenReject ? rejectCombo?.method : nil)
    saveCalibration(cal)
    var notes: [String] = []
    if pick.recall < 0.7 {
        notes.append("WARNING: it would catch only \(pct(pick.recall)) of your dead-key presses. Press a bit harder and more consistently, then recalibrate.")
    }
    if pick.strayPer100 > 2 {
        notes.append("WARNING: expect about \(fmt(pick.strayPer100, 1)) stray keys per 100 typed. Recalibrate with firmer, more consistent presses.")
    }
    if multi && keyAcc < 0.85 {
        notes.append("WARNING: it picks the right dead key only \(pct(keyAcc)) of the time. Use a clearly different spot per key and recalibrate, or remap one of them to an unused key instead.")
    }
    print("""

    saved \(configFile.path)
    using the \(bestChan) channel, threshold \(fmt(pick.thr)): catches about \(pct(pick.recall)) of dead-key presses, about \(fmt(pick.strayPer100, 1)) stray keys per 100 typed.\(multi ? " Right key \(pct(keyAcc)) of the time." : "")
    \(others.isEmpty ? "" : "Other choices:\n  " + others.joined(separator: "\n  ") + "\n")\(notes.isEmpty ? "Looks usable." : notes.joined(separator: "\n"))
    These numbers come from a short calibration (\(deadIdx.count) presses, \(noiseIdx.count) stray impacts in \(typed) typed keys), so treat them as rough.
    Next: `./tremorkey run --dry-run --verbose`, type for a bit, and check it prints the right key where you pressed.
    """)
}

// MARK: - run

func cmdRun(dry: Bool, verbose: Bool, typingWindow: Double, thresholdOverride: Double?, candidateOverride: Double?) {
    guard let cal = loadCalibration() else {
        if FileManager.default.fileExists(atPath: configFile.path) {
            fail("the saved calibration is from an older version: run `./tremorkey calibrate` again")
        }
        fail("no calibration yet: run `./tremorkey calibrate` first")
    }
    let thr = thresholdOverride ?? cal.threshold
    var s = Session()
    s.start()
    if cal.channel == "gyro" && !s.hasGyro { fail("calibration uses the gyroscope but it is not available") }
    // An impact must cross `candidate` before the threshold is even looked at, so the trigger can never
    // sit above the threshold (an old noisy calibration could otherwise force harder taps).
    let trigger = candidateOverride ?? (cal.channel == "accel" ? min(cal.candidate, thr) : cal.candidate)
    s.detector.candidate = trigger
    s.detector.windowNs = UInt64(cal.windowMs * 1e6)
    var keyClf: Classifier?       // which dead key?
    var rejectClf: Classifier?    // dead key, or a normal key's vibration?
    if let smp = cal.samples, let meth = cal.method {
        if cal.targets.count > 1 { keyClf = Classifier(samples: smp.filter { $0.label >= 0 }, mode: cal.featureMode, method: meth) }
        if cal.rejectsNoise == true, let rm = cal.rejectMode, let rmeth = cal.rejectMethod {
            rejectClf = Classifier(samples: collapsed(smp), mode: rm, method: rmeth)
        }
    }

    if !dry && !axTrusted(prompt: true) {
        print("""
        Accessibility permission is needed to post key presses. If macOS shows no prompt, add this terminal app by hand
        under System Settings > Privacy & Security > Accessibility, then quit and reopen the terminal and start
        tremorkey again. (Use --dry-run to test detection without it.)
        """)
        exit(3)
    }

    let src = CGEventSource(stateID: .hidSystemState)
    var injected = 0, ignoredCount = 0
    var recent: [UInt64] = []         // injection times, for the runaway guard
    var pausedUntil: UInt64 = 0
    let modMask: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]

    func postKey(_ code: UInt16) {
        let flags = CGEventSource.flagsState(.hidSystemState).intersection(modMask)
        let t = nowNs()
        s.hid.suppress(from: t &- 5_000_000, to: t &+ 60_000_000)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    s.detector.onImpact = { imp in
        let matched = imp.deltas.contains { $0 >= -cal.matchAfterMs && $0 <= cal.matchBeforeMs }
        let score = cal.channel == "gyro" ? imp.peakG : imp.peakA
        let now = nowNs()
        var verdict = "ignored (keyboard event explains it)"
        var act = false
        // A key calibrated under a shifted name (like "{") is only posted while Shift is held; without Shift
        // the impact can only be one of the other dead keys (so a space tap can no longer come out as "[").
        let shiftHeld = CGEventSource.flagsState(.hidSystemState).contains(.maskShift)
        let allowed: (Int) -> Bool = { l in l < 0 || l >= cal.targets.count || shiftHeld || !shiftOnly(cal.targets[l].name) }
        var pred = 0
        if let r = rejectClf, r.predict(encode(imp, mode: r.mode)) < 0 { pred = -1 }
        else if let k = keyClf { pred = k.predict(encode(imp, mode: k.mode), allowed: allowed) }
        else if cal.targets.count > 1 {
            let f = encode(imp, mode: cal.featureMode)
            pred = cal.targets.indices.filter(allowed).max { cosine(f, cal.targets[$0].centroid) < cosine(f, cal.targets[$1].centroid) } ?? 0
        }
        if pred >= 0 && pred < cal.targets.count && !allowed(pred) { pred = -2 }   // the only candidate needs Shift
        if matched {
            // a real key; nothing to do
        } else if score < thr {
            verdict = "ignored (too weak: \(fmt(score)) < \(fmt(thr)))"
        } else if pred == -2 {
            verdict = "ignored (no Shift held, and the only matching dead key is posted only with Shift)"
        } else if pred < 0 || pred >= cal.targets.count {
            verdict = "ignored (shaped like a normal key's vibration, not a dead key)"
        } else if now &- s.hid.lastKeyDown > UInt64(typingWindow * 1e9) {
            verdict = "ignored (not typing: no key in the last \(Int(typingWindow)) s)"
        } else if now < pausedUntil {
            verdict = "ignored (paused by runaway guard)"
        } else {
            act = true
            recent = recent.filter { now &- $0 < 1_000_000_000 } + [now]
            if recent.count > 8 {
                pausedUntil = now &+ 3_000_000_000
                print("!! more than 8 keys in a second, pausing for 3 s (is something shaking the laptop?)")
                act = false
                verdict = "ignored (runaway guard)"
            }
        }
        if act {
            let target = cal.targets[pred]
            injected += 1
            let label = target.name == "space" ? "SPACE" : "KEY \(target.name)"
            print("\(label)  score \(fmt(score))\(dry ? "  (dry run, nothing posted)" : "")  [\(injected)]")
            if !dry { postKey(target.keyCode) }
        } else {
            ignoredCount += 1
            if verbose { print("  .      accel \(fmt(imp.peakA)) gyro \(fmt(imp.peakG))  \(verdict)") }
        }
        return act
    }

    let sig = installSigint { print("\nkeys posted: \(injected), other impacts ignored: \(ignoredCount)") }
    _ = sig
    let keyNames = cal.targets.map { $0.name }.joined(separator: ",")
    print("""
    tremorkey running\(dry ? " (DRY RUN)" : ""). keys=\(keyNames) channel=\(cal.channel) threshold=\(fmt(thr)) trigger=\(fmt(trigger)) typing-window=\(Int(typingWindow))s\(cal.targets.count > 1 ? " key-accuracy=\(Int(cal.classifyAccuracy * 100))%" : "")\(rejectClf != nil ? " rejects-normal-key-shapes" : "")
    Keys are only posted within \(Int(typingWindow)) s of a real key press. Ctrl-C to stop.
    """)
    RunLoop.main.run()
}

// MARK: - main

let usage = """
tremorkey: replace dead MacBook keys (space, or others) by detecting their press from the motion sensor.

  tremorkey probe                      check sensors, HID timing and permissions
  tremorkey calibrate [--keys "space,{"]   teach it your dead key(s) (a few minutes; default: space)
  tremorkey run [--dry-run] [--verbose] [--typing-window S] [--threshold X] [--candidate X]
"""

/// Strict parsing of what follows the command: anything not listed is an error, so a typo such as
/// `--dryrun` can never quietly start live mode. Returns the switches given and each valued flag's text.
func parseArgs(_ command: String, _ rest: [String], switches: Set<String>, valued: Set<String>)
    -> (on: Set<String>, values: [String: String]) {
    var on = Set<String>()
    var values: [String: String] = [:]
    var i = 0
    while i < rest.count {
        let a = rest[i]
        if switches.contains(a) {
            on.insert(a)
        } else if valued.contains(a) {
            guard i + 1 < rest.count, !rest[i + 1].hasPrefix("--") else { fail("\(a) needs a value\n\n\(usage)", code: 64) }
            values[a] = rest[i + 1]
            i += 1
        } else {
            let hint = a.hasPrefix("-") ? "" : " (commands are probe, calibrate and run, and go first)"
            let allowed = (switches.union(valued)).sorted().joined(separator: " ")
            fail("unknown argument \"\(a)\" for `\(command)`\(hint). Allowed: \(allowed.isEmpty ? "none" : allowed)\n\n\(usage)", code: 64)
        }
        i += 1
    }
    return (on, values)
}

/// A number flag's value, or the default when absent. A value that is not a number in range is an error.
func number(_ v: [String: String], _ flag: String, min: Double, orDefault d: Double?) -> Double? {
    guard let text = v[flag] else { return d }
    guard let x = Double(text), x.isFinite, x >= min else { fail("\(flag) needs a number of at least \(min), got \"\(text)\"", code: 64) }
    return x
}

let args = Array(CommandLine.arguments.dropFirst())
let rest = Array(args.dropFirst())

switch args.first {
case "probe":
    _ = parseArgs("probe", rest, switches: [], valued: [])
    cmdProbe()
case "calibrate":
    let p = parseArgs("calibrate", rest, switches: [], valued: ["--keys"])
    cmdCalibrate(keys: parseKeys(p.values["--keys"] ?? "space"))
case "run":
    let p = parseArgs("run", rest, switches: ["--dry-run", "--verbose"],
                      valued: ["--typing-window", "--threshold", "--candidate"])
    cmdRun(dry: p.on.contains("--dry-run"), verbose: p.on.contains("--verbose"),
           typingWindow: number(p.values, "--typing-window", min: 0.1, orDefault: 3.0)!,
           thresholdOverride: number(p.values, "--threshold", min: 0, orDefault: nil),
           candidateOverride: number(p.values, "--candidate", min: 0, orDefault: nil))
case nil, "help", "-h", "--help":
    print(usage)
default:
    fail("unknown command \"\(args[0])\"\n\n\(usage)", code: 64)
}
