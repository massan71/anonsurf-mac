// Menu bar app. Unprivileged reads (state, exit check) call the Engine
// in-process. Privileged actions re-run this same binary as root through
// osascript's "with administrator privileges", so macOS shows its own
// password prompt; the app never sees or stores the password.

import AppKit
import SwiftUI

enum Phase: Equatable { case off, on, stale, busy(String) }

/// What the user should believe about their connection right now.
enum Health {
    case direct      // AnonSurf off: normal, non-anonymous connection
    case verifying   // on, Tor running, not confirmed yet
    case anonymous   // on, check.torproject.org confirms the exit is Tor
    case torDown     // on, but Tor is not working: kill switch blocks traffic
    case leak        // on, but the check says the exit is NOT Tor
    case stale       // settings left over from a crash or reboot
    case busy

    var color: NSColor {
        switch self {
        case .anonymous: return .systemGreen
        case .verifying, .busy: return .systemYellow
        case .torDown, .leak, .stale: return .systemRed
        case .direct: return .secondaryLabelColor
        }
    }
    var dot: String {
        switch self {
        case .anonymous: return "🟢"
        case .verifying, .busy: return "🟡"
        case .torDown, .leak, .stale: return "🔴"
        case .direct: return "⚪️"
        }
    }
    var symbol: String {
        switch self {
        case .anonymous: return "checkmark.shield.fill"
        case .verifying, .busy: return "shield.lefthalf.filled"
        case .torDown, .leak: return "xmark.shield.fill"
        case .stale: return "exclamationmark.triangle.fill"
        case .direct: return "shield.slash"
        }
    }
}

@MainActor
final class Surf: ObservableObject {
    @Published var state = SurfState()
    @Published var exit: ExitInfo?
    @Published var exitCheckFailed = false
    @Published var lastVerified: Date?
    @Published var busy: String?
    @Published var message: String?
    @Published var cliInstalled = Engine.cliInstalled
    @AppStorage("blockLAN") var blockLAN = false

    private var pollTimer: Timer?
    private var lastExitCheck = Date.distantPast

    var phase: Phase {
        if let b = busy { return .busy(b) }
        if state.stale { return .stale }
        return state.active ? .on : .off
    }

    var health: Health {
        switch phase {
        case .busy: return .busy
        case .stale: return .stale
        case .off: return .direct
        case .on:
            if !state.tor { return .torDown }
            if let e = exit { return e.IsTor ? .anonymous : .leak }
            return exitCheckFailed ? .torDown : .verifying
        }
    }

    var headline: String {
        switch health {
        case .anonymous: return "Anonymous: traffic goes through Tor"
        case .verifying: return "Tor running: verifying anonymity…"
        case .torDown: return state.tor ? "Tor not reachable: traffic blocked (no leak)"
                                        : "Tor stopped: traffic blocked (no leak)"
        case .leak: return "WARNING: exit is not a Tor node"
        case .stale: return "Inconsistent state: repair needed"
        case .direct: return "Not anonymous: direct connection"
        case .busy: return busy ?? "Working…"
        }
    }

    /// Coloured (non-template) menu bar icon.
    var menuBarImage: NSImage {
        let h = health
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(.init(paletteColors: [h.color]))
        let img = NSImage(systemSymbolName: h.symbol, accessibilityDescription: headline)?
            .withSymbolConfiguration(cfg) ?? NSImage()
        img.isTemplate = (h == .direct)   // grey "off" icon follows the menu bar theme
        return img
    }

    init() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        guard busy == nil else { return }
        Task {
            let s = await Task.detached { Engine.state() }.value
            if s != state {
                let justStarted = s.active && !state.active
                state = s
                if !s.active { exit = nil; exitCheckFailed = false; lastVerified = nil }
                if justStarted { lastExitCheck = .distantPast }
            }
            // Re-verify every 30 s while active; immediately after a change.
            if state.active, state.tor, Date().timeIntervalSince(lastExitCheck) > 30 {
                checkExit()
            }
        }
    }

    func checkExit() {
        lastExitCheck = Date()
        Task {
            if let e = await Task.detached(operation: { Engine.torCheck() }).value {
                exit = e
                exitCheckFailed = false
                lastVerified = Date()
            } else {
                exit = nil
                exitCheckFailed = true
            }
        }
    }

    func privileged(_ label: String, _ args: [String], then: (() -> Void)? = nil) {
        guard busy == nil else { return }
        busy = label
        message = nil
        Task {
            let r = await Shell.runAsAdmin(selfPath, args)
            busy = nil
            if r.status != 0 {
                message = r.err.contains("User canceled") ? "Cancelled" : Shell.lastLine(r.err.isEmpty ? r.out : r.err)
            } else {
                message = Shell.lastLine(r.out)
            }
            lastExitCheck = .distantPast
            refresh()
            then?()
        }
    }

    func start() { privileged("Starting…", blockLAN ? ["start", "--block-lan"] : ["start"]) }
    func stop() { privileged("Stopping…", ["stop"]) }
    func restart() { privileged("Restarting…", blockLAN ? ["restart", "--block-lan"] : ["restart"]) }
    func newIdentity() { privileged("New identity…", ["changeid"]) { [weak self] in self?.checkExit() } }

    func installCLI() {
        privileged("Installing…", ["install-cli"]) { [weak self] in
            self?.cliInstalled = Engine.cliInstalled
        }
    }
}

enum Shell {
    struct Result { var status: Int32; var out: String; var err: String }

    static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func lastLine(_ s: String) -> String {
        // Strip ANSI colours and the "[*] " prefix; keep the last line.
        let plain = s.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        let line = plain.split(separator: "\n").last.map(String.init) ?? ""
        return line.replacingOccurrences(of: #"^\[.\] "#, with: "", options: .regularExpression)
    }

    static func run(_ exe: String, _ args: [String]) async -> Result {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                let o = Pipe(), e = Pipe()
                p.standardOutput = o; p.standardError = e
                do { try p.run() } catch {
                    cont.resume(returning: Result(status: -1, out: "", err: error.localizedDescription)); return
                }
                let od = o.fileHandleForReading.readDataToEndOfFile()
                let ed = e.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: Result(status: p.terminationStatus,
                                              out: String(decoding: od, as: UTF8.self),
                                              err: String(decoding: ed, as: UTF8.self)))
            }
        }
    }

    /// Runs a command as root via the system authentication dialog.
    static func runAsAdmin(_ exe: String, _ args: [String]) async -> Result {
        let cmd = ([exe] + args).map(q).joined(separator: " ") + " 2>&1"
        let asEscaped = cmd.replacingOccurrences(of: "\\", with: "\\\\")
                           .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(asEscaped)\" with administrator privileges " +
                     "with prompt \"AnonSurf needs administrator rights to change network settings.\""
        return await run("/usr/bin/osascript", ["-e", script])
    }
}

struct MenuContent: View {
    @ObservedObject var surf: Surf

    var body: some View {
        Text("\(surf.health.dot)  \(surf.headline)")
        if surf.state.active {
            Text("Kill switch: on   Tor: \(surf.state.tor ? "running" : "stopped")")
            if let e = surf.exit {
                Text("Exit IP: \(e.IP)  \(e.IsTor ? "✓ Tor" : "✗ NOT Tor")")
            }
            if let t = surf.lastVerified {
                Text("Verified \(t.formatted(date: .omitted, time: .standard)) via check.torproject.org")
            }
        }
        if let m = surf.message, !m.isEmpty { Text(m) }
        Divider()

        switch surf.phase {
        case .off:
            Button("Start AnonSurf") { surf.start() }.keyboardShortcut("s")
        case .on:
            Button("Stop AnonSurf") { surf.stop() }.keyboardShortcut("s")
            Button("New Identity") { surf.newIdentity() }.keyboardShortcut("n")
            Button("Check Exit IP") { surf.checkExit() }
            Button("Restart") { surf.restart() }
        case .stale:
            Button("Repair (stop and restore settings)") { surf.stop() }
        case .busy:
            EmptyView()
        }
        Toggle("Block LAN traffic too", isOn: $surf.blockLAN)
            .disabled(surf.state.active || surf.busy != nil)
        Divider()
        if !surf.cliInstalled {
            Button("Install command-line tool (\(Cfg.cliLink))…") { surf.installCLI() }
                .disabled(surf.busy != nil)
        }
        Button("Quit AnonSurf") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

struct AnonSurfApp: App {
    @StateObject private var surf = Surf()

    init() { NSApplication.shared.setActivationPolicy(.accessory) }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(surf: surf)
        } label: {
            Image(nsImage: surf.menuBarImage)
        }
        .menuBarExtraStyle(.menu)
    }
}
