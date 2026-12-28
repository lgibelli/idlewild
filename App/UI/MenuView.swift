// SPDX-FileCopyrightText: 2026 Luca Gibelli
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import AppKit

/// The menu bar menu.
///
/// Built with `.menuBarExtraStyle(.menu)`, so this is a real NSMenu - system
/// highlighting, keyboard navigation, standard metrics - rather than a custom
/// floating panel. That constrains the content to genuine menu items: Button,
/// Text (renders disabled, useful for status lines), Divider, Section and Menu
/// for submenus. No custom layout, which is the whole point.
struct MenuView: View {
    @ObservedObject var monitor: Monitor
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @AppStorage(HistoryView.kindKey) private var historyKind: HistoryKind = .cpu

    var body: some View {
        status

        if !monitor.incidents.isEmpty {
            Divider()
            ForEach(monitor.incidents) { incident in
                IncidentMenu(incident: incident, monitor: monitor)
            }
        }

        // The Mac short of memory. The headline carries the details and the
        // one thing to do about the warning; the apps holding the memory stay
        // at the top level, because they are what the user came to read.
        if let swapping = monitor.swapping {
            Divider()
            Menu(swapping.headline) {
                if !monitor.swappingIgnored {
                    Button("Ignore Until It Stops") { monitor.ignoreSwapping() }
                    Divider()
                }
                ForEach(swapping.details, id: \.self) { Text($0) }
            }
            ForEach(swapping.top, id: \.name) { holder in
                Text(holder.text)
            }
        }

        // The machine as a whole. Status lines, not actions: there is no one
        // process to stop, and CPU History, below, has the rest.
        if let load = monitor.load {
            Divider()
            Text(load.summary)
            ForEach(load.top, id: \.name) { share in
                Text(share.text)
            }
        }

        // Apps holding a lot of memory while doing nothing. Not a warning: it
        // answers what could be closed to get memory back, for someone who has
        // come looking. Each app is a submenu with the way to quit it.
        if let idle = monitor.idle {
            Divider()
            Text("Idle and holding memory")
            ForEach(idle.holders, id: \.name) { holder in
                IdleHolderMenu(holder: holder, monitor: monitor)
            }
        }

        if Notifier.authorizationProblem != nil {
            Divider()
            Text("Notifications are turned off")
            Button("Open Notification Settings…") { Notifier.openSettings() }
        }

        Divider()
        Button(monitor.isPaused ? "Resume Monitoring" : "Pause Monitoring") {
            monitor.togglePause()
        }
        Button("CPU History\u{2026}") { openHistory(.cpu) }
        Button("Memory History\u{2026}") { openHistory(.memory) }
        Button("Settings…") { showSettings() }
            .keyboardShortcut(",", modifiers: .command)
        Button("About Idlewild") {
            openWindow(id: "about")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Check for Updates\u{2026}") { monitor.updates.checkForUpdates() }
            .disabled(!monitor.updates.canCheckForUpdates)

        Divider()
        Button("Quit Idlewild") { NSApp.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }

    @ViewBuilder
    private var status: some View {
        if monitor.isPaused {
            Text("Paused")
        } else if monitor.incidents.isEmpty {
            // "Nothing running away" on its own reads as "all is well", and
            // with half the cores in use or more it is not the whole truth.
            Text(monitor.swapping != nil ? "Nothing running away, but the Mac is swapping heavily"
                 : monitor.load != nil ? "Nothing running away, but the CPU is busy"
                 : "Nothing running away")
        } else {
            Text(monitor.incidents.count == 1
                 ? "1 process running away"
                 : "\(monitor.incidents.count) processes running away")
        }
    }

    /// One window shows both histories; the item says which to show, and an
    /// open window switches to it.
    private func openHistory(_ kind: HistoryKind) {
        historyKind = kind
        openWindow(id: "history")
        NSApp.activate(ignoringOtherApps: true)
    }

    /// An LSUIElement app is not activated by opening a window, so the Settings
    /// window appears behind whatever the user was working in. Activate the app
    /// and bring that specific window forward.
    private func showSettings() {
        openSettings()
        NSApp.activate(ignoringOtherApps: true)
        // The window exists only after openSettings() has been processed.
        DispatchQueue.main.async {
            let settings = NSApp.windows.first {
                $0.identifier?.rawValue == "com_apple_SwiftUI_Settings_window"
                    || $0.title == "Idlewild Settings"
            }
            settings?.makeKeyAndOrderFront(nil)
        }
    }
}

/// One runaway process, as a submenu. The actions live one level down so the
/// top level stays scannable when several things are misbehaving at once.
private struct IncidentMenu: View {
    let incident: Incident
    @ObservedObject var monitor: Monitor

    var body: some View {
        Menu("\(incident.name) — \(incident.menuSummary)") {
            Button("Force Quit") { perform { monitor.kill(incident) } }
            // Rules act on CPU runaways; a leak is judged on a fit, and its own
            // Force Quit is the right tool.
            if incident.kind == .cpu, !incident.path.isEmpty {
                Button("Always Force Quit \(incident.binaryName)\u{2026}") { alwaysForceQuit() }
            }
            if incident.canPause {
                Button("Pause It") { perform { monitor.suspend(incident) } }
            }
            Divider()
            Button("Ignore This Time") { monitor.dismiss(incident) }
            Button("Ignore for 1 Hour") { monitor.snooze(incident, for: 3600) }
            Button("Ignore Until Tomorrow") { monitor.snoozeUntilTomorrow(incident) }
            Button("Always Ignore \(incident.binaryName)") { monitor.alwaysAllow(incident) }
            Divider()
            if !incident.cause.isEmpty {
                Text(incident.cause.prefix(1).uppercased() + incident.cause.dropFirst())
            }
            if incident.heatWeight > 0.8 {
                Text("On performance cores — this is what heats the machine")
            }
            if incident.kind == .memory {
                Text(String(format: "Using %@, %.0f%% of memory", incident.footprintText,
                            incident.memoryShare * 100))
            }
            if incident.isLeaking {
                Text(incident.kind == .memory && incident.heldFor > 30
                     ? String(format: "Growing %.0f MB/min for %@", incident.growthMBPerMin,
                              formatDuration(incident.heldFor))
                     : String(format: "Memory growing %.0f MB/min", incident.growthMBPerMin))
            }
            if let f = incident.fillsIn, incident.kind == .memory {
                Text("At this rate it fills memory in \(formatDuration(f))")
            }
            if incident.underPressure && incident.swapUsedBytes > 0 {
                Text("The machine is swapping — \(formatBytes(incident.swapUsedBytes)) in use")
            }
            // verbatim: interpolating an Int into a Text key formats it with the
            // locale's grouping separator, so pid 26121 came out as "26.121".
            Text(verbatim: "pid \(incident.pid)")
        }
    }

    /// Asks how long to wait and whether to reopen it, then hands over. A rule
    /// for a process Idlewild cannot signal would be a promise it cannot keep,
    /// so that case is refused up front.
    private func alwaysForceQuit() {
        guard ProcessActions.canSignal(pid: incident.pid) else {
            showAlert("Not permitted",
                      "\(incident.name) belongs to another user, so Idlewild cannot stop it.")
            return
        }
        let restart = ProcessActions.restart(for: incident.pid, name: incident.binaryName)
        guard let rule = AutoQuitPrompt.ask(name: incident.binaryName, restart: restart,
                                            settings: monitor.settings) else { return }
        monitor.alwaysForceQuit(incident, rule: rule)
    }

    private func perform(_ op: () -> ProcessActions.Result) {
        report(op(), name: incident.name)
    }
}

/// One idle app holding memory, as a submenu: the ways to quit it, then what
/// it holds and since when.
private struct IdleHolderMenu: View {
    let holder: IdleMemory.Holder
    @ObservedObject var monitor: Monitor

    /// How many processes are listed by pid; the rest are counted.
    private static let listed = 4

    var body: some View {
        Menu(holder.text) {
            Button(quitTitle) { report(monitor.quit(holder, force: false), name: holder.name) }
            Button("Force " + quitTitle) { report(monitor.quit(holder, force: true), name: holder.name) }
            Divider()
            Text(String(format: "Holding %@, %.0f%% of memory", formatBytes(holder.bytes), holder.share * 100))
            // An app's footprint, like Activity Monitor's Memory column, counts
            // what of it is compressed at full size.
            Text("That counts what macOS has compressed, so quitting may free less")
            Text(verbatim: "Under 1% of a core in every minute since \(since)")
            Divider()
            ForEach(holder.members.prefix(Self.listed), id: \.pid) { m in
                Text(verbatim: "pid \(m.pid) \u{2014} \(formatBytes(m.bytes))")
            }
            if holder.members.count > Self.listed {
                Text(verbatim: "and \(holder.members.count - Self.listed) more processes")
            }
        }
    }

    /// What quitting means here: the app, its one process, or all of them.
    /// "Quit All 85 Processes" is the honest name for what a group of command
    /// line programs sharing a name would get.
    private var quitTitle: String {
        if ProcessActions.isApp(pids: holder.members.map(\.pid)) { return "Quit \(holder.name)" }
        return holder.members.count == 1 ? "Quit" : "Quit All \(holder.members.count) Processes"
    }

    private var since: String {
        holder.idleSince.formatted(date: holder.idleFor > 20 * 3600 ? .abbreviated : .omitted,
                                   time: .shortened)
    }
}

/// A menu cannot show inline errors, so report a failure the native way.
@MainActor
private func report(_ result: ProcessActions.Result, name: String) {
    switch result {
    case .ok, .gone:
        break
    case .notPermitted:
        showAlert("Not permitted", "\(name) belongs to another user, so Idlewild cannot stop it.")
    case .failed(let e):
        showAlert("Could not stop \(name)", "The system reported error \(e).")
    }
}

@MainActor
private func showAlert(_ title: String, _ body: String) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = body
    a.alertStyle = .warning
    NSApp.activate(ignoringOtherApps: true)
    a.runModal()
}