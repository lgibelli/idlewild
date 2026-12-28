#!/bin/bash
#
# SPDX-FileCopyrightText: 2026 Luca Gibelli
# SPDX-License-Identifier: GPL-3.0-or-later
# End-to-end test against processes we control, rather than whatever happens to
# be misbehaving on the machine. Spawns a deliberate CPU burner and a deliberate
# memory grower, asserts that Idlewild finds each for the right reason, and
# leaves everything else alone.
set -uo pipefail
cd "$(dirname "$0")/.."

WORK=$(mktemp -d)
BURNER=""
GROWER=""
cleanup() {
    [ -n "$BURNER" ] && kill -9 "$BURNER" 2>/dev/null
    [ -n "$GROWER" ] && kill -9 "$GROWER" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

pass=0; fail=0
check() { if [ "$1" = "0" ]; then echo "  PASS  $2"; pass=$((pass+1)); else echo "  FAIL  $2"; fail=$((fail+1)); fi; }

echo "building cli..."
swiftc -O -swift-version 5 -o "$WORK/idlewild-cli" cli/main.swift || exit 1

# A named, identifiable spinner so we can assert on it precisely.
cat > "$WORK/spinner.swift" <<'SWIFT'
var x = 0.0
while true { x += 1.0; if x > 1e18 { x = 0 } }
SWIFT
swiftc -O -o "$WORK/idlewild_test_spinner" "$WORK/spinner.swift" || exit 1

# A grower that leaks like a real leak: steadily, touching every page so it
# counts in the physical footprint, and at almost no CPU so the two alarms
# cannot be confused. It stops at 1 GB and holds, so a hung test cannot take
# the machine down with it. 16 MB/s fills any Mac within the fit's horizon
# while leaving the fit a minute of straight line to look at.
cat > "$WORK/grower.swift" <<'SWIFT'
import Foundation
let chunk = 8 << 20
var kept: [UnsafeMutableRawPointer] = []
while kept.count * chunk < (1 << 30) {
    let p = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
    memset(p, 1, chunk)
    kept.append(p)
    Thread.sleep(forTimeInterval: 0.5)       // 16 MB/s
}
while true { Thread.sleep(forTimeInterval: 60) }
SWIFT
swiftc -O -o "$WORK/idlewild_test_grower" "$WORK/grower.swift" || exit 1

echo "starting burner and grower..."
"$WORK/idlewild_test_spinner" & BURNER=$!
"$WORK/idlewild_test_grower" & GROWER=$!
sleep 3
ps -p $BURNER >/dev/null; check $? "burner is running (pid $BURNER)"
ps -p $GROWER >/dev/null; check $? "grower is running (pid $GROWER)"

echo "watching (threshold 70%, sustain 12s, memory 1% of RAM, scan every 4s)..."
LOG="$WORK/watch.log"
"$WORK/idlewild-cli" watch --threshold 70 --sustain 0.2 --interval 4 \
    --memory-share 1 --memory-sustain 0.4 > "$LOG" 2>&1 &
WATCH=$!
for _ in $(seq 1 40); do
    grep -q "pid $BURNER" "$LOG" && grep -q "pid $GROWER" "$LOG" && break
    sleep 2
done
kill $WATCH 2>/dev/null

grep -q "RUNAWAY" "$LOG"; check $? "detected a runaway process"
grep -q "idlewild_test_spinner" "$LOG"; check $? "found our burner specifically"
grep -q "idlewild_test_spinner" "$LOG"; check $? "identified the burner by name"
grep -q "pid $BURNER" "$LOG"; check $? "reported the correct pid"
grep -qE "likely cause:" "$LOG"; check $? "produced a cause"

# It must not accuse things that are merely present.
DUPES=$(grep -c "pid $BURNER" "$LOG")
[ "$DUPES" -eq 1 ] && check 0 "alerted exactly once for the burner" || check 1 "alerted $DUPES times for one process"

grep -q "MEMORY HOG" "$LOG"; check $? "detected a memory hog"
grep -q "idlewild_test_grower" "$LOG"; check $? "found our grower specifically"
grep -q "pid $GROWER" "$LOG"; check $? "reported the grower's pid"
grep -A2 "pid $GROWER" "$LOG" | grep -q "growing"; check $? "reported the grower as growing"
grep -A3 "pid $GROWER" "$LOG" | grep -q "leak"; check $? "called it a leak"
grep -A3 "pid $GROWER" "$LOG" | grep -q "fills memory in"; check $? "projected when it fills memory"
GDUPES=$(grep -c "pid $GROWER" "$LOG")
[ "$GDUPES" -eq 1 ] && check 0 "alerted exactly once for the grower" || check 1 "alerted $GDUPES times for the grower"
# The two alarms must not cross: the burner barely allocates and the grower
# barely computes.
grep -B1 "pid $BURNER" "$LOG" | grep -q "MEMORY HOG" && check 1 "burner was reported as a memory hog" || check 0 "burner was not reported as a memory hog"
grep -B1 "pid $GROWER" "$LOG" | grep -q "RUNAWAY" && check 1 "grower was reported as a CPU runaway" || check 0 "grower was not reported as a CPU runaway"

# The app's own engine, which the CLI above does not share: where CPU History
# files time. A launcher that execs into a busy program must leave the time
# under the program (an iOS Simulator app once filed hours under xpcproxy_sim),
# and a stored history with wrapped readings in it must come back with the real
# time kept and 584-year wraps gone. And the machine as a whole: a spinner on
# every core is eight processes none of which is the problem, so it is the
# machine that has to be reported busy, with the spinner named as the reason.
# And when the swapping counts as heavy, decided on running totals made up for
# it: a test cannot make a Mac swap without hurting it.
echo "checking the app's CPU accounting..."
# The burner shares the spinner's name; left running it would blur the figures.
kill -9 "$BURNER" "$GROWER" 2>/dev/null; BURNER=""; GROWER=""
mkdir -p "$WORK/engine"   # top-level code has to live in a main.swift
cat > "$WORK/engine/main.swift" <<'SWIFT'
import Foundation
import os
let log = Logger(subsystem: "idlewild-engine-test", category: "test")

func execNaming(_ spinner: String) -> Bool {
    let d = Detector(settings: AppSettings())
    Thread.sleep(forTimeInterval: 0.1)       // a scan under 50 ms after the last is ignored
    _ = d.scan()                             // learns where every counter stands
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    p.arguments = ["-e", "select(undef,undef,undef,0.4); exec \"\(spinner)\""]
    try! p.run()
    defer { kill(p.processIdentifier, SIGKILL) }
    Thread.sleep(forTimeInterval: 0.1)
    _ = d.scan()                             // first sight, while it is still perl
    let early = d.takeUsage().seconds
    Thread.sleep(forTimeInterval: 1.5)       // it has exec'd and burned about a second
    _ = d.scan()
    let later = d.takeUsage().seconds
    let spun = later["idlewild_test_spinner"] ?? 0, perl = later["perl"] ?? 0
    print(String(format: "  launcher seen: %@; then spinner %.2f s, perl %.3f s",
                 early["perl"] != nil ? "yes" : "no", spun, perl))
    return early["perl"] != nil && spun > 0.5 && perl < 0.1
}

/// The sustain window is -sustainMinutes on the command line, which
/// UserDefaults reads without anything being written.
func machineLoad(_ spinner: String) -> Bool {
    let settings = AppSettings()
    let d = Detector(settings: settings)
    let window = settings.sustainSeconds
    Thread.sleep(forTimeInterval: 0.1)
    _ = d.scan()
    let began = Date()
    let burners = (0..<HostCPU.cores).map { _ -> Process in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: spinner)
        try! p.run()
        return p
    }
    defer { burners.forEach { kill($0.processIdentifier, SIGKILL) } }

    let named = { (l: MachineLoad?) in l?.top.first { $0.name == "idlewild_test_spinner" } }
    var early = false                        // called busy before a whole window was in
    var found: (load: MachineLoad, share: MachineLoad.Share, said: String, after: TimeInterval)?
    for _ in 0..<Int(window) + 15 {
        Thread.sleep(forTimeInterval: 1)
        _ = d.scan()
        let t = Date().timeIntervalSince(began)
        if d.load != nil, t < window - 0.5 { early = true }
        if let l = d.load, let s = named(l) { found = (l, s, l.summary, t); break }
    }
    guard let found else { print("  the machine was never reported busy"); return false }

    burners.forEach { kill($0.processIdentifier, SIGKILL) }
    let stopped = Date()
    var gone: TimeInterval?                  // the machine may well stay busy; the spinner may not
    for _ in 0..<Int(window) + 15 {
        Thread.sleep(forTimeInterval: 1)
        _ = d.scan()
        if named(d.load) == nil { gone = Date().timeIntervalSince(stopped); break }
    }
    print(String(format: "  %@, said after %.0f s; spinners %.1f cores; out of it %@",
                 found.said, found.after, found.share.cores,
                 gone.map { String(format: "%.0f s after they stopped", $0) } ?? "never"))
    let of = Double(found.load.of)
    return !early && found.load.cores >= of * Detector.busyAt && found.load.cores <= of * 1.05
        && found.share.cores >= of / 4 && gone != nil
}

/// Swap traffic at a steady rate, scanned every 30 s unless told otherwise,
/// half of it read back unless told otherwise. What is written stays in swap.
struct SwapSim {
    var w = SwapWatch()
    var t = 1000.0, written = 0.0, read = 0.0, used = 0.0
    var step = 30.0
    init(step: Double = 30) {
        self.step = step
        w.add(at: t, written: 0, readBack: 0, used: 0)   // the first scan, which only learns the totals
    }
    mutating func run(_ seconds: Double, mbps: Double, readShare: Double = 0.5) -> [Bool] {
        var seen: [Bool] = []
        for _ in 0..<Int(seconds / step) {
            t += step
            let moved = mbps * step * 1_048_576
            written += moved * (1 - readShare)
            used += moved * (1 - readShare)
            read += moved * readShare
            seen.append(w.add(at: t, written: UInt64(written), readBack: UInt64(read), used: UInt64(used)))
        }
        return seen
    }
}

func swapDecision() -> Bool {
    var ok = true
    func expect(_ c: Bool, _ what: String) { if !c { print("  wrong: " + what); ok = false } }
    let mb = 1_048_576.0

    var a = SwapSim()
    expect(!a.run(570, mbps: 20).contains(true), "heavy before a whole window was in")
    expect(a.run(30, mbps: 20) == [true], "not heavy after ten minutes at 20 MB/s")
    expect(a.w.since == 1000, "the episode does not start where the window did")
    let win = a.w.window
    expect(win.map { abs($0.written / mb - 10) < 0.01 && abs($0.readBack / mb - 10) < 0.01
                     && abs($0.steady / mb - 20) < 0.01 } == true,
           "the rates are not what was moved")
    expect(a.w.usedThen == 0 && win.map { abs(Double($0.used) / mb - 6000) < 1 } == true,
           "the swap in use is not what it was when the episode began and what it is now")
    expect(!a.run(300, mbps: 0).contains(false), "cleared while the average was still 10 MB/s")
    expect(a.run(300, mbps: 0).last == false, "still heavy after ten minutes of nothing")

    // An app swapped out overnight, woken while Idlewild has long been
    // watching: 3 GB read back at once, more than the 2.4 GB that ten
    // minutes at 4 MB/s comes to.
    var b = SwapSim()
    _ = b.run(900, mbps: 0.2)
    let woken = b.run(30, mbps: 3072.0 / 30, readShare: 1)
    expect(!(woken + b.run(1200, mbps: 0.2)).contains(true), "a single 3 GB restore was called heavy")

    // Cold memory put out to swap all at once, with nothing read back.
    var e = SwapSim()
    _ = e.run(900, mbps: 0.2)
    let put = e.run(30, mbps: 2600.0 / 30, readShare: 0)
    expect(!(put + e.run(1200, mbps: 0.2)).contains(true), "a single 2.6 GB put out to swap was called heavy")

    // The same on top of swapping that is real but too little to warn of.
    var f = SwapSim()
    _ = f.run(900, mbps: 1.5)
    let onTop = f.run(30, mbps: 2600.0 / 30, readShare: 0)
    expect(!(onTop + f.run(1200, mbps: 1.5)).contains(true), "one burst on top of 1.5 MB/s was called heavy")

    var c = SwapSim()                            // sitting between the two thresholds
    expect(!c.run(1200, mbps: 3).contains(true), "3 MB/s was called heavy")
    _ = c.run(600, mbps: 8)
    expect(!c.run(1200, mbps: 3).contains(false), "3 MB/s ended an episode that started higher")

    // After an episode the apps read back what was put out, with nothing
    // written: the shortage is over, however long the reading goes on.
    var g = SwapSim()
    _ = g.run(600, mbps: 20)
    let after = g.run(630, mbps: 2.5, readShare: 1)
    expect(after.first == true, "the episode ended as soon as the writing stopped, not a window after")
    expect(after.last == false, "reading back alone kept an episode going past a window")
    expect(!g.run(1200, mbps: 2.5, readShare: 1).contains(true), "reading back alone started an episode")

    // Scanned every five minutes, the slowest Settings allows: steady
    // swapping is still caught and a burst is still left out.
    var h = SwapSim(step: 300)
    expect(h.run(600, mbps: 8).last == true, "steady swapping missed at five-minute scans")
    var k = SwapSim(step: 300)
    _ = k.run(900, mbps: 0.2)
    let slow = k.run(300, mbps: 2600.0 / 300, readShare: 0)
    expect(!(slow + k.run(1200, mbps: 0.2)).contains(true), "a burst was called heavy at five-minute scans")

    // Scanned every 10 s, as while a suspect is watched: a burst spread over
    // a minute of scans is still one burst, and steady swapping is caught.
    var m = SwapSim(step: 10)
    _ = m.run(900, mbps: 0.2)
    let spread = m.run(60, mbps: 2600.0 / 60, readShare: 0)
    expect(!(spread + m.run(1200, mbps: 0.2)).contains(true), "a burst over six scans was called heavy")
    var q = SwapSim(step: 10)
    expect(q.run(600, mbps: 8).last == true, "steady swapping missed at 10 s scans")

    var d = SwapSim()
    _ = d.run(600, mbps: 20)
    d.written = 0; d.read = 0                    // the totals started again
    expect(d.run(30, mbps: 20) == [false], "a counter that went back was not a fresh start")

    print("  swap decision: " + (ok ? "as expected" : "wrong"))
    return ok
}

struct Stored: Codable { var version = 1; var fine: [Slice]; var coarse: [Slice]; var open: Slice? }

func wraps(_ dir: String) -> Bool {
    let w = Slice.wrap
    var s = Slice(start: 0)
    s.apps = ["three": 3 * w + 12.5, "stepback": w - 0.0005, "honest": 100]
    s.other = w + 2
    var ok = s.removeWraps() == 3 && abs(s.apps["three"]! - 12.5) < 0.001
        && s.apps["stepback"] == nil && s.apps["honest"] == 100 && abs(s.other - 2) < 0.001
        && s.removeWraps() == 0
    let now = Date().timeIntervalSince1970
    var hour = Slice(start: (now / 3600).rounded(.down) * 3600)
    hour.seen = 300; hour.busy = 600; hour.apps = ["xpcproxy_sim": w + 22.4, "OneDrive": 30]
    var five = hour; five.start = (now / 300).rounded(.down) * 300 - 300
    let url = URL(fileURLWithPath: dir).appendingPathComponent("history.plist")
    try! PropertyListEncoder().encode(Stored(fine: [five], coarse: [hour], open: nil)).write(to: url)
    let loaded = CPUHistory(url: url).snapshot()
    let all = loaded.fine + loaded.coarse
    ok = ok && all.count == 2 && all.allSatisfy {
        abs(($0.apps["xpcproxy_sim"] ?? 0) - 22.4) < 0.001 && $0.apps["OneDrive"] == 30
    }
    let saved = try! PropertyListDecoder().decode(Stored.self, from: Data(contentsOf: url))
    return ok && (saved.fine + saved.coarse).allSatisfy { $0.apps.values.allSatisfy { $0 < w / 2 } }
}

/// The memory history: a scan files every app's memory and the swap, slices
/// merge and fold it, a history saved before there was any still loads with
/// its CPU time, and what is recorded survives a save.
func memoryHistory(_ dir: String) -> Bool {
    var ok = true
    func expect(_ c: Bool, _ what: String) { if !c { print("  wrong: " + what); ok = false } }

    let d = Detector(settings: AppSettings())
    Thread.sleep(forTimeInterval: 0.1)
    _ = d.scan()                             // learns where every counter stands
    _ = d.takeUsage()
    Thread.sleep(forTimeInterval: 0.5)
    _ = d.scan()
    let m = d.takeUsage().memory
    let held = (m.apps.values.reduce(0, +) + m.other) / max(m.seen, 0.001)
    print(String(format: "  one scan: %.2f s measured, %.1f GB held, %d apps named, %.1f GB of swap in use",
                 m.seen, held / 1_073_741_824, m.apps.count, m.swapUsed / max(m.seen, 0.001) / 1_073_741_824))
    expect(m.seen > 0.3 && m.seen < 2, "the scan's memory does not cover the time between scans")
    expect(held > 256 * 1_048_576, "a Mac's apps came to less than 256 MB")
    expect(!m.apps.isEmpty, "no app was named")

    var u = Usage()
    u.span = 30
    u.memory = MemoryRecord(seen: 30, apps: ["a": 3e10, "b": 2e10, "c": 1e10], other: 5e9,
                            swapWritten: 4e8, swapRead: 1e8, swapHeavy: 30, swapUsed: 6e10)
    var s = Slice(start: 0)
    s.add(u)
    s.add(u)
    expect(s.memory?.seen == 60 && s.memory?.apps["a"] == 6e10 && s.memory?.swapHeavy == 60,
           "adding scans to a slice does not add up their memory")
    var old = Slice(start: 0)
    old.seen = 300
    old.merge(s)
    expect(old.memory?.seen == 60, "a slice without memory took nothing from one with it")
    s.fold(keeping: 1)
    expect(s.memory?.apps.count == 1 && s.memory?.other == 1e10 + 6e10,
           "folding a slice does not fold its memory into everything else")

    // As 1.3.1 and earlier wrote it: slices with no memory in them at all.
    let now = Date().timeIntervalSince1970
    let five = (now / 300).rounded(.down) * 300 - 300, hour = (now / 3600).rounded(.down) * 3600
    let plain: [String: Any] = ["start": five, "seen": 300.0, "busy": 600.0, "other": 0.0, "apps": ["OneDrive": 30.0]]
    var hourly = plain; hourly["start"] = hour
    let stored: [String: Any] = ["version": 1, "fine": [plain], "coarse": [hourly]]
    let url = URL(fileURLWithPath: dir).appendingPathComponent("memory-history.plist")
    try! PropertyListSerialization.data(fromPropertyList: stored, format: .binary, options: 0).write(to: url)
    let h = CPUHistory(url: url)
    let before = h.snapshot()
    expect(before.fine.count == 1 && before.fine[0].apps["OneDrive"] == 30 && before.fine[0].memory == nil,
           "a history saved before there was memory in it did not load as it was")
    h.record(u, at: Date())
    h.save()
    let after = CPUHistory(url: url).snapshot()
    let open = after.fine.last?.memory
    expect(open?.seen == 30 && open?.swapRead == 1e8 && after.fine.first?.apps["OneDrive"] == 30,
           "the memory recorded did not survive a save, or the CPU time before it did not")

    print("  memory history: " + (ok ? "as expected" : "wrong"))
    return ok
}

/// When an app counts as idle, decided on CPU time made up for it: a minute at
/// a time whatever the scan interval, a tick is not work, a busy minute is.
func idleDecision() -> Bool {
    var ok = true
    func expect(_ c: Bool, _ what: String) { if !c { print("  wrong: " + what); ok = false } }
    /// Scans of `scan` seconds for `seconds`, app "a" using `cores` throughout.
    /// Returns when it was idle since, scan by scan.
    func run(_ w: inout IdleWatch, _ t: inout Double, _ seconds: Double, scan: Double,
             cores: Double, watched: Bool = true) -> [Double?] {
        var seen: [Double?] = []
        for _ in 0..<Int((seconds / scan).rounded()) {
            t += scan
            w.add(at: t, span: scan, cpu: ["a": cores * scan], watching: watched ? ["a"] : [])
            seen.append(w.idleSince("a", at: t))
        }
        return seen
    }

    for scan in [5.0, 30.0, 120.0, 300.0] {
        let at = " at \(Int(scan)) s scans"
        var w = IdleWatch(), t = 1000.0
        let before = run(&w, &t, 1800 - scan, scan: scan, cores: 0.001)
        expect(!before.contains { $0 != nil }, "listed before half an hour" + at)
        expect(run(&w, &t, scan, scan: scan, cores: 0.001) == [1000], "not listed after half an hour, or idle since the wrong time" + at)
        // A minute of work, or the one scan that covers it.
        let busy = max(60, scan)
        expect(run(&w, &t, busy, scan: scan, cores: 0.05).last == .some(nil), "still listed after a busy minute" + at)
        let back = t
        let again = run(&w, &t, 1800, scan: scan, cores: 0)
        expect(again.dropLast().allSatisfy { $0 == nil } && again.last == .some(back),
               "the clock did not start again after the busy minute" + at)
    }

    // One garbage collection, 0.3 CPU-seconds in a minute, is not work.
    var g = IdleWatch(), tg = 1000.0
    _ = run(&g, &tg, 1800, scan: 30, cores: 0)
    tg += 30; g.add(at: tg, span: 30, cpu: ["a": 0.3], watching: ["a"])
    expect(g.idleSince("a", at: tg) == 1000, "a tick ended it")
    expect(run(&g, &tg, 30, scan: 30, cores: 0) == [1000], "a tick ended it once its minute closed")

    // A minute not over yet that has used a minute's allowance ends it now.
    var p = IdleWatch(), tp = 1000.0
    _ = run(&p, &tp, 1800, scan: 5, cores: 0)
    tp += 5; p.add(at: tp, span: 5, cpu: ["a": 1], watching: ["a"])
    expect(p.idleSince("a", at: tp) == nil, "still listed while using a core")

    // Out of the watched apps for one scan, it starts again from scratch.
    var f = IdleWatch(), tf = 1000.0
    _ = run(&f, &tf, 1800, scan: 30, cores: 0)
    _ = run(&f, &tf, 30, scan: 30, cores: 0, watched: false)
    expect(!run(&f, &tf, 1770, scan: 30, cores: 0).contains { $0 != nil }, "remembered across a scan it was not watched")

    var r = IdleWatch(), tr = 1000.0
    _ = run(&r, &tr, 1800, scan: 30, cores: 0)
    r.reset()
    expect(r.idleSince("a", at: tr) == nil, "remembered across a reset")

    print("  idle decision: " + (ok ? "as expected" : "wrong"))
    return ok
}

/// A process that takes memory and then sleeps is listed, once idle for the
/// shortened wait, under its own name with its pid and its memory; one the
/// same size keeping a core busy is not; the idle one leaves the list when it
/// exits. The threshold is -memoryShareThreshold on the command line.
func idleHolding(_ idler: String, _ busy: String) -> Bool {
    let d = Detector(settings: AppSettings())
    d.idleWatch = IdleWatch(step: 2, after: 8)
    Thread.sleep(forTimeInterval: 0.1)
    _ = d.scan()
    func start(_ path: String, _ args: [String] = []) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try! p.run()
        return p
    }
    let i = start(idler), b = start(busy, ["busy"])
    defer { kill(i.processIdentifier, SIGKILL); kill(b.processIdentifier, SIGKILL) }
    let began = Date()
    let iname = (idler as NSString).lastPathComponent, bname = (busy as NSString).lastPathComponent
    var busyListed = false
    var found: (holder: IdleMemory.Holder, after: TimeInterval)?
    for _ in 0..<40 {
        Thread.sleep(forTimeInterval: 1)
        _ = d.scan()
        if d.idle?.holders.contains(where: { $0.name == bname }) == true { busyListed = true }
        if let h = d.idle?.holders.first(where: { $0.name == iname }) {
            found = (h, Date().timeIntervalSince(began))
            break
        }
    }
    guard let found else { print("  the idle process was never listed"); return false }
    for _ in 0..<4 {                         // the busy one has had as long, and longer
        Thread.sleep(forTimeInterval: 1)
        _ = d.scan()
        if d.idle?.holders.contains(where: { $0.name == bname }) == true { busyListed = true }
    }
    // Quit acts only on the processes that were listed: this one, not one that
    // has been given its pid since, and not one that has exited.
    guard let m = found.holder.members.first(where: { $0.pid == i.processIdentifier }) else {
        print("  listed without its pid"); return false
    }
    let reused = IdleMemory.Member(pid: m.pid, bytes: m.bytes, startAbs: m.startAbs &+ 1)
    let known = m.isStillRunning && !reused.isStillRunning
    kill(i.processIdentifier, SIGKILL)
    i.waitUntilExit()
    let told = known && !m.isStillRunning
    Thread.sleep(forTimeInterval: 0.5)
    _ = d.scan()
    let gone = d.idle?.holders.contains { $0.name == iname } != true

    let h = found.holder
    let expected = Double(ProcessInfo.processInfo.physicalMemory) * 0.0075
    print(String(format: "  %@ after %.0f s, pid %@; busy one listed: %@; gone once it exited: %@; told from a reused pid: %@",
                 h.text, found.after, h.members.map { String($0.pid) }.joined(separator: ", "),
                 busyListed ? "yes" : "no", gone ? "yes" : "no", told ? "yes" : "no"))
    // The clock can start up to a scan before the process does: a new app's
    // first scan covers the time since the one before.
    return found.after >= 7 && told
        && Double(h.bytes) >= expected * 0.9 && !busyListed && gone
}

let a = CommandLine.arguments
switch a.count > 2 ? a[1] : "" {
case "exec":  exit(execNaming(a[2]) ? 0 : 1)
case "wraps": exit(wraps(a[2]) ? 0 : 1)
case "busy":  exit(machineLoad(a[2]) ? 0 : 1)
case "swap":  exit(swapDecision() ? 0 : 1)
case "memory": exit(memoryHistory(a[2]) ? 0 : 1)
case "idle":  exit(idleDecision() ? 0 : 1)
case "holding": exit(a.count > 3 && idleHolding(a[2], a[3]) ? 0 : 1)
default:      print("usage: engine-test exec SPINNER | wraps DIR | busy SPINNER | swap - | memory DIR | idle - | holding IDLER BUSY"); exit(2)
}
SWIFT
# Takes 0.75% of the Mac's memory, touching every page so it counts, and then
# either sleeps or keeps a core busy. Copied under a second name for the busy
# one, so the two are filed as different apps.
cat > "$WORK/holder.swift" <<'SWIFT'
import Foundation
let bytes = Int(ProcessInfo.processInfo.physicalMemory / 400 * 3)
let p = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16384)
memset(p, 1, bytes)
if CommandLine.arguments.dropFirst().first == "busy" {
    var x = 0.0
    while true { x += 1.0; if x > 1e18 { x = 0 } }
}
while true { Thread.sleep(forTimeInterval: 60) }
SWIFT
swiftc -O -o "$WORK/idlewild_test_idler" "$WORK/holder.swift" || exit 1
cp "$WORK/idlewild_test_idler" "$WORK/idlewild_test_busyholder"

swiftc -swift-version 5 -target arm64-apple-macos14.0 -o "$WORK/engine-test" \
    App/Engine/Detector.swift App/Engine/History.swift App/Engine/ProcessSampler.swift \
    App/Support/AppSettings.swift "$WORK/engine/main.swift" || exit 1
"$WORK/engine-test" exec "$WORK/idlewild_test_spinner"
check $? "a launched program's CPU is filed under its own name, not the launcher's"
"$WORK/engine-test" wraps "$WORK"
check $? "a stored history loses its wrapped readings and keeps the real time"
"$WORK/engine-test" busy "$WORK/idlewild_test_spinner" -sustainMinutes 0.1
check $? "a machine kept busy by many processes is reported busy, and the spinner named for it"
"$WORK/engine-test" swap -
check $? "heavy swapping is told from one burst and from reading back alone, and an episode ends once it has eased or stopped writing"
"$WORK/engine-test" memory "$WORK"
check $? "a scan files every app's memory and the swap, and a history from before there was memory still loads"
"$WORK/engine-test" idle -
check $? "an app counts as idle a minute at a time whatever the scan interval: a tick is not work, a busy minute is"
"$WORK/engine-test" holding "$WORK/idlewild_test_idler" "$WORK/idlewild_test_busyholder" -memoryShareThreshold 0.5
check $? "a process holding memory and doing nothing is listed once idle long enough, and one keeping a core busy is not"

echo
echo "--- watch output ---"; sed 's/^/  /' "$LOG" | head -30
echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
