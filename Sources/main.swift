// One binary, two faces:
//   AnonSurf.app opened from Finder / `open`  -> menu bar app
//   anonsurf-mac <command> in a terminal       -> command-line tool
// The menu bar app runs its privileged actions by re-invoking this same
// binary as root through the macOS administrator dialog.

import Foundation

let usage = """
\(Cfg.prog) \(Cfg.version): route macOS traffic through Tor, with a pf kill switch

Usage: sudo \(Cfg.prog) <command> [options]

Commands:
  start [--block-lan]   Start Tor, enable the kill switch, set proxies and DNS.
                        --block-lan also blocks direct traffic to local networks.
  stop                  Restore network settings, remove the kill switch, stop Tor.
  restart [--block-lan] stop, then start.
  status                Show whether AnonSurf is active and whether traffic is on Tor.
  changeid              Ask Tor for new circuits (new exit IP for new connections).
  myip                  Show the exit IP seen through Tor (no root needed).
  state                 Print state as JSON (no root needed).
  dry-run [--block-lan] Print the torrc and pf rules start would use; change nothing.
  install-cli           Link \(Cfg.cliLink) to this binary.
  uninstall             Stop, then remove the \(Cfg.torUser) user, \(Cfg.stateDir) and the CLI link.
  gui                   Open the menu bar app.
  version               Print the version.

Extra Tor settings (bridges, for example) go in \(Cfg.torrcD)/*.conf.
"""

func fail(_ m: String) -> Never {
    let (r, z) = Log.color ? ("\u{1B}[31m", "\u{1B}[0m") : ("", "")
    FileHandle.standardError.write(Data("\(r)[x]\(z) \(m)\n".utf8))
    exit(1)
}

func needRoot(_ args: [String]) {
    guard getuid() != 0 else { return }
    let argv = ["/usr/bin/sudo", selfPath] + args
    var cargs = argv.map { strdup($0) } + [nil]
    execv("/usr/bin/sudo", &cargs)
    fail("could not re-run with sudo")
}

func parseBlockLAN(_ rest: ArraySlice<String>) -> Bool {
    switch rest.first {
    case nil: return false
    case "--block-lan": return true
    case let o?: fail("unknown option: \(o)")
    }
}

/// Roll back if a terminal user presses Ctrl-C during start.
var signalSources: [DispatchSourceSignal] = []
func rollbackOnInterrupt() {
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        s.setEventHandler {
            Log.warn("interrupted, rolling back")
            Engine.stop()
            exit(1)
        }
        s.resume()
        signalSources.append(s)
    }
}

func runCLI(_ args: [String]) -> Never {
    let cmd = args[0], rest = args.dropFirst()
    switch cmd {
    case "-h", "--help", "help": print(usage); exit(0)
    case "version", "--version": print("\(Cfg.prog) \(Cfg.version)"); exit(0)
    case "state":
        let d = try! JSONEncoder().encode(Engine.state())
        print(String(decoding: d, as: UTF8.self)); exit(0)
    case "myip":
        let r = Engine.torCheckRaw()
        if r.isEmpty { fail("no answer from check.torproject.org through Tor") }
        print(r); exit(0)
    case "dry-run":
        let uid = Engine.torUID() ?? "<uid of \(Cfg.torUser)>"
        print("# ---- \(Cfg.torrc)\n" + Engine.torrcText())
        print("# ---- pf anchor \(Cfg.pfAnchor)\n" + Engine.pfRulesText(uid: uid, blockLAN: parseBlockLAN(rest)), terminator: "")
        exit(0)
    case "gui":
        sh("/usr/bin/open", [URL(fileURLWithPath: selfPath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path])
        exit(0)
    case "start", "restart":
        _ = parseBlockLAN(rest)   // reject bad options before asking for a password
    case "stop", "status", "changeid", "install-cli", "uninstall":
        break
    default:
        FileHandle.standardError.write(Data((usage + "\n").utf8)); exit(2)
    }

    needRoot(args)
    do {
        switch cmd {
        case "start":
            let lan = parseBlockLAN(rest)
            rollbackOnInterrupt()
            try Engine.start(blockLAN: lan)
        case "stop": Engine.stop()
        case "restart":
            let lan = parseBlockLAN(rest)
            Engine.stop()
            rollbackOnInterrupt()
            try Engine.start(blockLAN: lan)
        case "status": exit(Engine.status() ? 0 : 1)
        case "changeid": try Engine.changeID()
        case "install-cli": try Engine.installCLI()
        case "uninstall": Engine.uninstall()
        default: break
        }
    } catch {
        fail("\(error)")
    }
    exit(0)
}

let args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") }

if !args.isEmpty {
    runCLI(args)
} else if isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0 {
    // Bare `anonsurf-mac` in a terminal: show help rather than spawning the GUI.
    print(usage)
    exit(0)
} else {
    AnonSurfApp.main()
}
