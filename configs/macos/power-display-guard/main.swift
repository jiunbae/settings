import CoreGraphics
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Darwin

// PowerDisplayGuard — enforces this Mac's sleep policy where pmset cannot.
//
// pmset is the single source of the timers: `pmset -c` keeps the Mac awake on
// AC, `pmset -b` sets the battery display/sleep minutes. The guard adds only
// what pmset cannot do:
//   - lid closed on AC: SleepDisabled = 1 on AC and for 60 s after switching
//     to battery (the AC supply blips), 0 after that and whenever it exits;
//   - the same 60 s grace for idle sleep, with assertions held only then;
//   - a keep-awake override (override.json, written by BarShelf), up to 12 h;
//   - lid already closed when SleepDisabled goes back to 0: macOS acts on the
//     lid only at the moment it closes, so a lid closed on AC or during the
//     grace would leave the Mac awake. The guard then puts it to sleep, past
//     every assertion, as closing the lid would have done.
//
// On battery (after the grace, with no override) it also enforces the battery
// timers against agents: coding agents run `caffeinate` while they work, which
// would keep the Mac awake on battery indefinitely. When the user has been idle
// for the battery display-sleep time it turns the display off, and for the
// battery sleep time it puts the Mac to sleep, ignoring `caffeinate` started by
// an agent (claude, codex, aas) and powerd's display-is-on assertion. A
// `caffeinate` the person started, and any other app's assertion — audio,
// video, Xcode tests — is still honoured.
// Amphetamine and BarShelf never touch SleepDisabled; only this process does.
//
// Files (mode 0600) in ~/Library/Application Support/PowerDisplayGuard/:
//   status.json    written here on change and at least every 5 s
//   override.json  written by BarShelf (tmp + rename), deleted to cancel

let guardVersion = "5"
let graceSeconds: TimeInterval = 60
let overrideCap: TimeInterval = 12 * 3600
let lidClosedMinBattery = 20
let displayOffMargin: TimeInterval = 5   // let macOS turn the display off first
let sleepRetry: TimeInterval = 60        // between sleep requests that did not take

// MARK: - Policy (pure, covered by --self-test)

struct GracePolicy {
    var wasOnAC = false
    var batterySince: TimeInterval?
    /// True on AC and during the grace: the window in which the lid keeps the Mac awake.
    mutating func keepAwake(onAC: Bool, now: TimeInterval) -> Bool {
        if onAC {
            wasOnAC = true
            batterySince = nil
            return true
        }
        guard wasOnAC else { return false }
        if batterySince == nil { batterySince = now }
        return now - batterySince! < graceSeconds
    }
    func graceRemaining(now: TimeInterval) -> Int? {
        guard let since = batterySince, now - since < graceSeconds else { return nil }
        return Int((graceSeconds - (now - since)).rounded(.up))
    }
}

struct Override: Codable, Equatable {
    var id: String?
    var createdAt: String?
    var until: String
    var lidClosed: Bool?
    var source: String?
}

struct OverrideState: Equatable {
    var active: Bool
    var effectiveUntil: Date
    var capped: Bool
    var lidClosedEffective: Bool
    var note: String?
}

let iso: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

func parseDate(_ s: String?) -> Date? {
    guard let s else { return nil }
    if let d = iso.date(from: s) { return d }
    let frac = ISO8601DateFormatter()
    frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return frac.date(from: s)
}

/// The cap counts from when the override was made (createdAt, never later
/// than the file's mtime or now), so re-reading the file does not extend it.
func evaluate(_ o: Override, written: Date, now: Date, onAC: Bool, battery: Int?) -> OverrideState? {
    guard let requested = parseDate(o.until) else { return nil }
    let created = min(parseDate(o.createdAt) ?? written, written, now)
    let cap = created.addingTimeInterval(overrideCap)
    let until = min(requested, cap)
    let capped = requested > cap
    var notes: [String] = []
    if capped { notes.append("capped at 12 h") }
    var lid = o.lidClosed ?? false
    if lid, !onAC, let battery, battery <= lidClosedMinBattery {
        lid = false
        notes.append("battery ≤ \(lidClosedMinBattery) %: lid-closed ignored")
    }
    return OverrideState(active: now < until, effectiveUntil: until, capped: capped,
                         lidClosedEffective: lid, note: notes.isEmpty ? nil : notes.joined(separator: "; "))
}

// MARK: - Battery idle policy (pure, covered by --self-test)

struct Blocker: Codable, Equatable {
    var pid: Int
    var process: String
    var type: String
    var assertionName: String?
    var startedByAgent: Bool? = nil   // set for caffeinate: an agent is among its ancestors
}

/// Ancestor process names (nearest first) that mark a coding agent.
func isAgentChain(_ names: [String]) -> Bool {
    names.contains { $0 == "claude" || $0 == "aas" || $0.lowercased().hasPrefix("codex") }
}

/// Assertions that do not count on battery: an agent's `caffeinate`, and the
/// one powerd holds for as long as the display is on.
func ignoredOnBattery(_ b: Blocker) -> Bool {
    if b.process == "caffeinate" { return b.startedByAgent == true }
    return b.process == "powerd" && b.assertionName == "Powerd - Prevent sleep while display is on"
}

/// pmset -c already keeps the Mac awake on AC; the guard's own assertions only
/// bridge the grace after unplugging and a keep-awake override.
func holdAssertions(onAC: Bool, inPowerWindow: Bool, overrideActive: Bool) -> Bool {
    overrideActive || (!onAC && inPowerWindow)
}

func preventsIdleSleep(_ type: String) -> Bool {
    type == "PreventUserIdleSystemSleep" || type == "PreventUserIdleDisplaySleep"
        || type == "NoIdleSleepAssertion" || type == "NoDisplaySleepAssertion"
}

func preventsDisplaySleep(_ type: String) -> Bool {
    type == "PreventUserIdleDisplaySleep" || type == "NoDisplaySleepAssertion"
}

enum IdleAction: Equatable { case none, displayOff, sleep }

struct BatteryIdlePolicy {
    var displayOffSent = false
    var lastIdle: TimeInterval = 0
    var lastSleepRequest: TimeInterval = -.infinity

    /// idle: seconds since the last user input. awakeFor: seconds since the
    /// guard last saw the Mac wake (or start). Timers are pmset minutes, 0 = never.
    mutating func decide(idle: TimeInterval, awakeFor: TimeInterval, now: TimeInterval, displayMinutes: Int,
                         sleepMinutes: Int, displayAsleep: Bool, blockers: [Blocker]) -> IdleAction {
        if idle < lastIdle { displayOffSent = false }   // the user came back
        lastIdle = idle
        let honoured = blockers.filter { !ignoredOnBattery($0) && preventsIdleSleep($0.type) }
        if sleepMinutes > 0, honoured.isEmpty {
            let threshold = TimeInterval(max(sleepMinutes, displayMinutes) * 60)
            // awakeFor keeps a wake without user input from being sent straight back.
            if idle >= threshold, awakeFor >= threshold, now - lastSleepRequest >= sleepRetry {
                lastSleepRequest = now
                return .sleep
            }
        }
        if displayMinutes > 0, !displayAsleep, !displayOffSent,
           !honoured.contains(where: { preventsDisplaySleep($0.type) }),
           idle >= TimeInterval(displayMinutes * 60) + displayOffMargin {
            displayOffSent = true
            return .displayOff
        }
        return .none
    }
}

/// Sleeps a Mac whose lid was closed while SleepDisabled was 1.
struct LidClosedPolicy {
    var lastSleepRequest: TimeInterval = -.infinity

    /// lidShouldSleep: the lid is closed and macOS would sleep for it (false with
    /// an external display in use). allowed: on battery, SleepDisabled 0 and wanted 0.
    mutating func shouldSleep(lidShouldSleep: Bool, allowed: Bool, awakeFor: TimeInterval, now: TimeInterval) -> Bool {
        // awakeFor lets a maintenance (dark) wake finish its work first.
        guard lidShouldSleep, allowed, awakeFor >= sleepRetry, now - lastSleepRequest >= sleepRetry else { return false }
        lastSleepRequest = now
        return true
    }
}

/// Reads `displaysleep` and `sleep` from `pmset -g` (the active profile).
func parseTimers(_ pmset: String) -> (display: Int, sleep: Int)? {
    var display: Int?, sleep: Int?
    for line in pmset.split(separator: "\n") {
        let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard f.count >= 2, let v = Int(f[1]) else { continue }
        if f[0] == "displaysleep" { display = v }
        if f[0] == "sleep" { sleep = v }
    }
    guard let display, let sleep else { return nil }
    return (display, sleep)
}

// MARK: - Status file

struct StatusOverride: Codable, Equatable {
    var id: String?
    var createdAt: String?
    var until: String
    var requestedUntil: String?
    var lidClosed: Bool
    var lidClosedEffective: Bool
    var note: String?
    var source: String?
}

struct Status: Codable, Equatable {
    var version = 1
    var updatedAt = ""
    var guardPid: Int
    var guardVersion: String
    var onAC: Bool
    var phase: String          // ac | grace | battery | override
    var graceRemaining: Int?
    var holding: Bool
    var sleepDisabled: Bool
    var batteryPercent: Int?
    var override: StatusOverride?
    var blockers: [Blocker]
    var batterySleepBlockedBy: [String]?   // on battery: assertions still honoured
}

func phase(onAC: Bool, powerHold: Bool, overrideActive: Bool) -> String {
    if overrideActive { return "override" }
    if onAC { return "ac" }
    return powerHold ? "grace" : "battery"
}

func encode(_ status: Status) -> Data {
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    return (try? e.encode(status)) ?? Data()
}

// MARK: - Self-test and samples

func selfTest() {
    var p = GracePolicy()
    precondition(!p.keepAwake(onAC: false, now: 0))
    precondition(p.keepAwake(onAC: true, now: 1))
    precondition(p.keepAwake(onAC: false, now: 2))
    precondition(p.keepAwake(onAC: true, now: 3))
    precondition(p.keepAwake(onAC: false, now: 10))
    precondition(p.graceRemaining(now: 10) == 60)
    precondition(p.keepAwake(onAC: false, now: 69.9))
    precondition(!p.keepAwake(onAC: false, now: 70))
    precondition(p.graceRemaining(now: 70) == nil)
    precondition(!p.keepAwake(onAC: false, now: 100))
    precondition(p.keepAwake(onAC: true, now: 101))

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let o2h = Override(id: "a", createdAt: iso.string(from: t0), until: iso.string(from: t0 + 7200), lidClosed: true, source: "barshelf")
    let s = evaluate(o2h, written: t0, now: t0 + 60, onAC: true, battery: 80)!
    precondition(s.active && !s.capped && s.lidClosedEffective && s.note == nil)
    precondition(!evaluate(o2h, written: t0, now: t0 + 7200, onAC: true, battery: 80)!.active)
    let low = evaluate(o2h, written: t0, now: t0 + 60, onAC: false, battery: 20)!
    precondition(low.active && !low.lidClosedEffective && low.note!.contains("lid-closed ignored"))
    precondition(evaluate(o2h, written: t0, now: t0 + 60, onAC: true, battery: 5)!.lidClosedEffective)
    let o20h = Override(id: "b", createdAt: iso.string(from: t0), until: iso.string(from: t0 + 72000), lidClosed: false, source: nil)
    let c = evaluate(o20h, written: t0, now: t0 + 60, onAC: true, battery: 80)!
    precondition(c.capped && c.effectiveUntil == t0 + overrideCap && c.note == "capped at 12 h")
    // A createdAt in the future cannot push the cap out.
    let future = Override(id: "c", createdAt: iso.string(from: t0 + 86400), until: iso.string(from: t0 + 90000), lidClosed: nil, source: nil)
    precondition(evaluate(future, written: t0, now: t0, onAC: true, battery: 80)!.effectiveUntil == t0 + overrideCap)
    precondition(evaluate(Override(id: nil, createdAt: nil, until: "garbage", lidClosed: nil, source: nil), written: t0, now: t0, onAC: true, battery: nil) == nil)

    precondition(phase(onAC: true, powerHold: true, overrideActive: false) == "ac")
    precondition(phase(onAC: false, powerHold: true, overrideActive: false) == "grace")
    precondition(phase(onAC: false, powerHold: false, overrideActive: false) == "battery")
    precondition(phase(onAC: false, powerHold: false, overrideActive: true) == "override")

    precondition(holdAssertions(onAC: false, inPowerWindow: true, overrideActive: false))     // grace
    precondition(!holdAssertions(onAC: true, inPowerWindow: true, overrideActive: false))     // AC: pmset -c
    precondition(!holdAssertions(onAC: false, inPowerWindow: false, overrideActive: false))   // battery
    precondition(holdAssertions(onAC: true, inPowerWindow: true, overrideActive: true))       // override
    precondition(isAgentChain(["claude", "aas", "-zsh", "tmux"]) && isAgentChain(["codex-code-mode-host"]))
    precondition(!isAgentChain(["-zsh", "Terminal"]) && !isAgentChain([]))

    let caf = Blocker(pid: 1, process: "caffeinate", type: "PreventUserIdleSystemSleep", assertionName: "caffeinate command-line tool", startedByAgent: true)
    let cafD = Blocker(pid: 2, process: "caffeinate", type: "PreventUserIdleDisplaySleep", assertionName: "caffeinate command-line tool", startedByAgent: true)
    let mine = Blocker(pid: 5, process: "caffeinate", type: "PreventUserIdleSystemSleep", assertionName: "caffeinate command-line tool", startedByAgent: false)
    let powerd = Blocker(pid: 3, process: "powerd", type: "PreventUserIdleSystemSleep", assertionName: "Powerd - Prevent sleep while display is on")
    let audio = Blocker(pid: 4, process: "coreaudiod", type: "PreventUserIdleDisplaySleep", assertionName: "com.apple.audio.context1.preventuseridledisplaysleep")
    let agents = [caf, cafD, powerd]
    var b = BatteryIdlePolicy()
    // Active user: nothing. Display timer passed (with margin): display off once.
    precondition(b.decide(idle: 30, awakeFor: 999, now: 0, displayMinutes: 1, sleepMinutes: 2, displayAsleep: false, blockers: agents) == .none)
    precondition(b.decide(idle: 64, awakeFor: 999, now: 1, displayMinutes: 1, sleepMinutes: 2, displayAsleep: false, blockers: agents) == .none)
    precondition(b.decide(idle: 65, awakeFor: 999, now: 2, displayMinutes: 1, sleepMinutes: 2, displayAsleep: false, blockers: agents) == .displayOff)
    precondition(b.decide(idle: 66, awakeFor: 999, now: 3, displayMinutes: 1, sleepMinutes: 2, displayAsleep: false, blockers: agents) == .none)
    // Sleep timer passed despite caffeinate: sleep, then not again within the retry window.
    precondition(b.decide(idle: 120, awakeFor: 999, now: 4, displayMinutes: 1, sleepMinutes: 2, displayAsleep: true, blockers: agents) == .sleep)
    precondition(b.decide(idle: 130, awakeFor: 999, now: 30, displayMinutes: 1, sleepMinutes: 2, displayAsleep: true, blockers: agents) == .none)
    precondition(b.decide(idle: 190, awakeFor: 999, now: 64, displayMinutes: 1, sleepMinutes: 2, displayAsleep: true, blockers: agents) == .sleep)
    // Just woken without input: wait a full timer before sleeping again.
    var w = BatteryIdlePolicy()
    precondition(w.decide(idle: 900, awakeFor: 10, now: 0, displayMinutes: 1, sleepMinutes: 1, displayAsleep: true, blockers: agents) == .none)
    precondition(w.decide(idle: 960, awakeFor: 60, now: 50, displayMinutes: 1, sleepMinutes: 1, displayAsleep: true, blockers: agents) == .sleep)
    // User input re-arms display off.
    var r = BatteryIdlePolicy()
    precondition(r.decide(idle: 70, awakeFor: 0, now: 0, displayMinutes: 1, sleepMinutes: 10, displayAsleep: false, blockers: []) == .displayOff)
    precondition(r.decide(idle: 2, awakeFor: 0, now: 1, displayMinutes: 1, sleepMinutes: 10, displayAsleep: false, blockers: []) == .none)
    precondition(r.decide(idle: 70, awakeFor: 0, now: 2, displayMinutes: 1, sleepMinutes: 10, displayAsleep: false, blockers: []) == .displayOff)
    // Audio (or any other app) is honoured: no display off, no sleep.
    var a = BatteryIdlePolicy()
    precondition(a.decide(idle: 9999, awakeFor: 9999, now: 0, displayMinutes: 1, sleepMinutes: 1, displayAsleep: false, blockers: agents + [audio]) == .none)
    // A caffeinate the person started is honoured too.
    var m = BatteryIdlePolicy()
    precondition(m.decide(idle: 9999, awakeFor: 9999, now: 0, displayMinutes: 1, sleepMinutes: 1, displayAsleep: true, blockers: agents + [mine]) == .none)
    // Timers of 0 mean never.
    var z = BatteryIdlePolicy()
    precondition(z.decide(idle: 9999, awakeFor: 9999, now: 0, displayMinutes: 0, sleepMinutes: 0, displayAsleep: false, blockers: []) == .none)
    // Lid closed during the grace: sleep as soon as it is allowed, retry each minute.
    var l = LidClosedPolicy()
    precondition(!l.shouldSleep(lidShouldSleep: true, allowed: false, awakeFor: 999, now: 0))   // AC, grace or lid override
    precondition(!l.shouldSleep(lidShouldSleep: false, allowed: true, awakeFor: 999, now: 1))   // lid open or external display
    precondition(l.shouldSleep(lidShouldSleep: true, allowed: true, awakeFor: 999, now: 2))
    precondition(!l.shouldSleep(lidShouldSleep: true, allowed: true, awakeFor: 999, now: 61))
    precondition(!l.shouldSleep(lidShouldSleep: true, allowed: true, awakeFor: 20, now: 100))   // dark wake
    precondition(l.shouldSleep(lidShouldSleep: true, allowed: true, awakeFor: 60, now: 140))
    let t = parseTimers(" Sleep On Power Button 1\n displaysleep         1\n sleep                1 (sleep prevented by caffeinate, powerd)\n disksleep 10\n")!
    precondition(t.display == 1 && t.sleep == 1)
    precondition(parseTimers("nothing") == nil)
    print("PASS: grace policy, override evaluation (expiry, 12 h cap, future createdAt, low-battery lid), phases, assertion window, agent detection, battery idle (display off, sleep past agent caffeinate, wake cooldown, honoured audio and own caffeinate, timers), lid closed before sleep was allowed")
}

func writeSamples(to dir: String) {
    let t0 = iso.date(from: "2026-10-26T03:00:00Z")!
    let caffeinate = Blocker(pid: 75068, process: "caffeinate", type: "PreventUserIdleSystemSleep", assertionName: "caffeinate command-line tool")
    func status(_ phase: String, onAC: Bool, grace: Int?, holding: Bool, sd: Bool, battery: Int?, override: StatusOverride?) -> Status {
        Status(updatedAt: iso.string(from: t0), guardPid: 91566, guardVersion: guardVersion, onAC: onAC, phase: phase,
               graceRemaining: grace, holding: holding, sleepDisabled: sd, batteryPercent: battery, override: override, blockers: [caffeinate])
    }
    let ov = StatusOverride(id: "6F1C2A7E-0B7D-4E7A-9C1B-2F7C5E1D9A10", createdAt: iso.string(from: t0), until: iso.string(from: t0 + 7200),
                            requestedUntil: nil, lidClosed: true, lidClosedEffective: true, note: nil, source: "barshelf")
    var capped = ov; capped.until = iso.string(from: t0 + overrideCap); capped.requestedUntil = iso.string(from: t0 + 20 * 3600)
    capped.lidClosed = false; capped.lidClosedEffective = false; capped.note = "capped at 12 h"
    var lowLid = ov; lowLid.lidClosedEffective = false; lowLid.note = "battery ≤ 20 %: lid-closed ignored"
    let samples: [(String, Status)] = [
        ("ac", status("ac", onAC: true, grace: nil, holding: true, sd: true, battery: 100, override: nil)),
        ("grace", status("grace", onAC: false, grace: 42, holding: true, sd: true, battery: 97, override: nil)),
        ("battery", status("battery", onAC: false, grace: nil, holding: false, sd: false, battery: 96, override: nil)),
        ("override", status("override", onAC: false, grace: nil, holding: true, sd: true, battery: 88, override: ov)),
        ("override-capped", status("override", onAC: true, grace: nil, holding: true, sd: true, battery: 100, override: capped)),
        ("override-lid-ignored", status("override", onAC: false, grace: nil, holding: true, sd: false, battery: 18, override: lowLid)),
    ]
    for (name, s) in samples { try! encode(s).write(to: URL(fileURLWithPath: "\(dir)/status-\(name).json")) }
    print("wrote \(samples.count) samples to \(dir)")
}

if CommandLine.arguments.contains("--self-test") { selfTest(); exit(0) }
if let i = CommandLine.arguments.firstIndex(of: "--write-samples"), i + 1 < CommandLine.arguments.count {
    writeSamples(to: CommandLine.arguments[i + 1]); exit(0)
}

// MARK: - System access

let dir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/PowerDisplayGuard")
let statusURL = dir.appendingPathComponent("status.json")
let overrideURL = dir.appendingPathComponent("override.json")
umask(0o077) // status.json and its temp file are created 0600

func report(_ message: String) {
    print("\(iso.string(from: Date())) \(message)")
    fflush(stdout)
}

func onACPower() -> Bool {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else {
        return false
    }
    return source as String == kIOPSACPowerValue
}

func batteryPercent() -> Int? {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
              let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
        return cur * 100 / max
    }
    return nil
}

// proc_name fails for root-owned processes such as powerd; the kernel's
// p_comm via sysctl does not need privileges.
func processName(_ pid: pid_t) -> String {
    var name = [CChar](repeating: 0, count: 256)
    if proc_name(pid, &name, UInt32(name.count)) > 0 { return String(cString: name) }
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return "" }
    return withUnsafeBytes(of: info.kp_proc.p_comm) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
}

func parentPid(_ pid: pid_t) -> pid_t? {
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info.kp_eproc.e_ppid
}

func ancestorNames(_ pid: pid_t, depth: Int = 8) -> [String] {
    var names: [String] = [], current = pid
    for _ in 0..<depth {
        guard let parent = parentPid(current), parent > 1 else { break }
        names.append(processName(parent))
        current = parent
    }
    return names
}

// Other processes' sleep-preventing assertions; read through IOKit, no pmset spawn.
func blockers() -> [Blocker] {
    var raw: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
          let byPid = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
    let me = Int(getpid())
    var out: [Blocker] = []
    for (pidNumber, list) in byPid where pidNumber.intValue != me {
        let process = processName(pidNumber.int32Value)
        for a in list {
            guard let type = a["AssertType"] as? String,
                  type.contains("Prevent") || type.hasPrefix("NoIdle") || type.hasPrefix("NoDisplay") else { continue }
            out.append(Blocker(pid: pidNumber.intValue, process: process.isEmpty ? "pid \(pidNumber)" : process,
                               type: type, assertionName: a["AssertName"] as? String,
                               startedByAgent: process == "caffeinate"
                                   ? isAgentChain(ancestorNames(pidNumber.int32Value)) : nil))
        }
    }
    return out.sorted { ($0.process, $0.pid, $0.type) < ($1.process, $1.pid, $1.type) }
}

// Runs only the two commands sudoers allows without a password:
// /usr/bin/pmset -a disablesleep 1 and /usr/bin/pmset -a disablesleep 0.
func setSleepDisabled(_ on: Bool) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    task.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]
    do { try task.run(); task.waitUntilExit() } catch { report("disablesleep \(on ? 1 : 0) failed to start: \(error)"); return }
    if task.terminationStatus != 0 { report("disablesleep \(on ? 1 : 0) failed (status \(task.terminationStatus))") }
}

func sleepDisabled() -> Bool? {
    let task = Process(), pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    task.arguments = ["-g"]
    task.standardOutput = pipe
    do { try task.run() } catch { return nil }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    task.waitUntilExit()
    guard let line = out.split(separator: "\n").first(where: { $0.contains("SleepDisabled") }) else { return nil }
    return line.split(whereSeparator: { $0 == " " || $0 == "\t" }).last == "1"
}

/// Seconds since the last keyboard, mouse or trackpad input.
func hidIdleSeconds() -> TimeInterval? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    guard let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? NSNumber else { return nil }
    return value.doubleValue / 1_000_000_000
}

/// True when the lid is closed and macOS would sleep for it (not in closed-display mode).
func lidShouldSleep() -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != 0 else { return false }
    defer { IOObjectRelease(service) }
    func flag(_ key: String) -> Bool {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
    }
    return flag("AppleClamshellState") && flag("AppleClamshellCausesSleep")
}

func pmsetOutput(_ args: [String]) -> (status: Int32, out: String)? {
    let task = Process(), pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    task.arguments = args
    task.standardOutput = pipe
    task.standardError = pipe
    do { try task.run() } catch { return nil }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    task.waitUntilExit()
    return (task.terminationStatus, out)
}

func readOverride() -> (Override, Date)? {
    guard let data = try? Data(contentsOf: overrideURL),
          let mtime = (try? FileManager.default.attributesOfItem(atPath: overrideURL.path))?[.modificationDate] as? Date,
          let o = try? JSONDecoder().decode(Override.self, from: data) else { return nil }
    return (o, mtime)
}

// MARK: - Loop

var policy = GracePolicy()
var assertions: [IOPMAssertionID] = []
var previousAC: Bool?
var lastSleepCheck: TimeInterval = -.infinity
var lastPowerChange: TimeInterval = 0
var knownSleepDisabled: Bool?
var lastStatus: Status?
var lastStatusWrite: TimeInterval = -.infinity
var lastOverrideID: String?
var idlePolicy = BatteryIdlePolicy()
var lidPolicy = LidClosedPolicy()
var timers: (display: Int, sleep: Int)?
var lastTimerRead: TimeInterval = -.infinity
var lastTickWall = Date()
var lastTickUptime: TimeInterval = 0
var awakeSince: TimeInterval = 0

/// On battery after the grace: turn the display off or sleep past agents' caffeinate.
func enforceBatteryIdle(uptime: TimeInterval, blockers: [Blocker]) {
    if timers == nil || uptime - lastTimerRead >= 30 {
        lastTimerRead = uptime
        if let out = pmsetOutput(["-g"])?.out, let t = parseTimers(out) { timers = t }
    }
    guard let timers, let idle = hidIdleSeconds() else { return }
    let action = idlePolicy.decide(idle: idle, awakeFor: uptime - awakeSince, now: uptime,
                                   displayMinutes: timers.display, sleepMinutes: timers.sleep,
                                   displayAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0, blockers: blockers)
    let ignored = Set(blockers.filter(ignoredOnBattery).map(\.process)).sorted().joined(separator: ", ")
    switch action {
    case .none: return
    case .displayOff:
        report("Battery idle \(Int(idle)) s: display off (ignoring \(ignored.isEmpty ? "nothing" : ignored))")
        if let r = pmsetOutput(["displaysleepnow"]), r.status != 0 { report("displaysleepnow failed: \(r.out)") }
    case .sleep:
        report("Battery idle \(Int(idle)) s: sleeping now (ignoring \(ignored.isEmpty ? "nothing" : ignored))")
        if let r = pmsetOutput(["sleepnow"]), r.status != 0 { report("sleepnow failed: \(r.out)") }
    }
}

// Re-checked on every change of the wanted value; every 2 s for 90 s after a
// power change (Amphetamine resets SleepDisabled when it starts), otherwise
// every 30 s, so pmset is not spawned every second.
func enforceSleepDisabled(_ want: Bool, now: TimeInterval, force: Bool) {
    let interval: TimeInterval = now - lastPowerChange < 90 ? 2 : 30
    guard force || now - lastSleepCheck >= interval else { return }
    lastSleepCheck = now
    guard let current = sleepDisabled() else { return }
    knownSleepDisabled = current
    guard current != want else { return }
    setSleepDisabled(want)
    knownSleepDisabled = want
    report("SleepDisabled \(want ? 1 : 0)")
}

func setHolding(_ hold: Bool) {
    if hold && assertions.isEmpty {
        for type in [kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypePreventUserIdleSystemSleep] {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     "PowerDisplayGuard" as CFString, &id)
            if result == kIOReturnSuccess { assertions.append(id) } else { report("Assertion creation failed: \(result)") }
        }
        report("Keep-awake held (\(assertions.count) assertions: grace or override)")
    } else if !hold && !assertions.isEmpty {
        for id in assertions { IOPMAssertionRelease(id) }
        assertions.removeAll()
        report("Keep-awake released; normal sleep settings apply")
    }
}

var lastWantSleepDisabled: Bool?

func update() {
    let uptime = ProcessInfo.processInfo.systemUptime
    let now = Date()
    // The 1 s timer does not fire while asleep: a large wall-clock gap means the Mac just woke.
    if now.timeIntervalSince(lastTickWall) - (uptime - lastTickUptime) > 5 { awakeSince = uptime }
    lastTickWall = now
    lastTickUptime = uptime
    let ac = onACPower()
    if previousAC != ac {
        report(ac ? "AC connected" : "Battery power (60-second grace if previously on AC)")
        previousAC = ac
        lastPowerChange = uptime
    }
    let powerHold = policy.keepAwake(onAC: ac, now: uptime)
    let battery = batteryPercent()

    var ovState: OverrideState?
    var ov: Override?
    if let (o, mtime) = readOverride() {
        ov = o
        ovState = evaluate(o, written: mtime, now: now, onAC: ac, battery: battery)
        if let s = ovState, !s.active, let (again, mtime2) = readOverride(), mtime2 == mtime,
           let s2 = evaluate(again, written: mtime2, now: now, onAC: ac, battery: battery), !s2.active {
            try? FileManager.default.removeItem(at: overrideURL)
            report("Override \(o.id ?? "-") expired; removed")
            ov = nil; ovState = nil; lastOverrideID = nil
        }
    }
    if ov?.id != lastOverrideID {
        if let o = ov, let s = ovState { report("Override \(o.id ?? "-") until \(iso.string(from: s.effectiveUntil)) lidClosed=\(s.lidClosedEffective)\(s.note.map { " (\($0))" } ?? "")") }
        else if lastOverrideID != nil { report("Override cancelled") }
        lastOverrideID = ov?.id
    }
    let overrideActive = ovState?.active ?? false
    let holding = holdAssertions(onAC: ac, inPowerWindow: powerHold, overrideActive: overrideActive)
    let wantSD = powerHold || (overrideActive && ovState!.lidClosedEffective)

    setHolding(holding)
    enforceSleepDisabled(wantSD, now: uptime, force: wantSD != lastWantSleepDisabled)
    lastWantSleepDisabled = wantSD

    let others = blockers()
    if lidPolicy.shouldSleep(lidShouldSleep: lidShouldSleep(), allowed: !ac && !wantSD && knownSleepDisabled == false,
                             awakeFor: uptime - awakeSince, now: uptime) {
        let past = Set(others.filter { preventsIdleSleep($0.type) }.map(\.process)).sorted().joined(separator: ", ")
        report("Lid closed on battery: sleeping now (past \(past.isEmpty ? "nothing" : past))")
        if let r = pmsetOutput(["sleepnow"]), r.status != 0 { report("sleepnow failed: \(r.out)") }
    }
    let onBatteryIdle = !ac && !powerHold && !overrideActive
    if onBatteryIdle { enforceBatteryIdle(uptime: uptime, blockers: others) }
    else { idlePolicy = BatteryIdlePolicy() }

    var statusOverride: StatusOverride?
    if let o = ov, let s = ovState, s.active {
        statusOverride = StatusOverride(id: o.id, createdAt: o.createdAt, until: iso.string(from: s.effectiveUntil),
                                        requestedUntil: s.capped ? o.until : nil, lidClosed: o.lidClosed ?? false,
                                        lidClosedEffective: s.lidClosedEffective, note: s.note, source: o.source)
    }
    var status = Status(guardPid: Int(getpid()), guardVersion: guardVersion, onAC: ac,
                        phase: phase(onAC: ac, powerHold: powerHold, overrideActive: overrideActive),
                        graceRemaining: ac ? nil : policy.graceRemaining(now: uptime), holding: holding,
                        sleepDisabled: knownSleepDisabled ?? wantSD, batteryPercent: battery,
                        override: statusOverride, blockers: others,
                        batterySleepBlockedBy: onBatteryIdle
                            ? others.filter { !ignoredOnBattery($0) && preventsIdleSleep($0.type) }
                                .map { "\($0.process): \($0.assertionName ?? $0.type)" }
                            : nil)
    if status != lastStatus || uptime - lastStatusWrite >= 5 {
        lastStatus = status
        status.updatedAt = iso.string(from: now)
        do {
            try encode(status).write(to: statusURL, options: .atomic)
            lastStatusWrite = uptime
        } catch { report("status.json write failed: \(error)") }
    }
}

// On SIGTERM/SIGINT (launchctl bootout, logout, shutdown) leave lid-closed
// sleep allowed: SleepDisabled is a persistent system setting and must not
// stay on without this process enforcing the policy. Assertions are released
// by macOS when the process exits.
func installSignalHandlers() -> [DispatchSourceSignal] {
    [SIGTERM, SIGINT].map { sig in
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler {
            setHolding(false)
            setSleepDisabled(false)
            report("Signal \(sig): released keep-awake, SleepDisabled 0, exiting")
            exit(0)
        }
        src.resume()
        return src
    }
}

try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let signalSources = installSignalHandlers()
lastTickUptime = ProcessInfo.processInfo.systemUptime
awakeSince = lastTickUptime
report("PowerDisplayGuard \(guardVersion) started (pid \(getpid()))")
update()
let timer = Timer(timeInterval: 1, repeats: true) { _ in update() }
RunLoop.main.add(timer, forMode: .common)
RunLoop.main.run()
