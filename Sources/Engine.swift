// Engine: everything that changes the system. Shared by the CLI and the
// menu bar app. Privileged functions must run as root.
//
// Homebrew's tor is built without transparent-proxy support on macOS, so
// instead of redirecting packets this:
//   1. loads a pf anchor that blocks all outbound traffic except Tor's own
//      (matched by a dedicated system user), loopback and, optionally, LAN;
//   2. runs tor as that user, with SOCKS, HTTPS-tunnel and DNS ports;
//   3. points every network service's SOCKS proxy, HTTPS proxy and DNS at Tor.

import Foundation

enum Cfg {
    static let prog = "anonsurf-mac"
    static let version = "0.3.0"   // build.sh reads this for Info.plist
    static let torUser = "_anonsurf"
    static let stateDir = "/var/db/anonsurf-mac"
    static let torData = stateDir + "/tor"
    static let torrc = stateDir + "/torrc"
    static let torrcD = stateDir + "/torrc.d"
    static let pfRules = stateDir + "/pf.rules"
    static let pfToken = stateDir + "/pf.token"
    static let netState = stateDir + "/network.state"
    static let activeFlag = stateDir + "/active"
    static let pidFile = torData + "/tor.pid"
    static let cookieFile = torData + "/control_auth_cookie"
    static let logFile = torData + "/notice.log"
    static let pfAnchor = "com.apple/anonsurf"
    static let socksPort = 9060
    static let httpTunnelPort = 9062
    static let controlPort = 9061
    static let dnsPort = 53
    static let bootstrapTimeout: TimeInterval = 120
    static let lanNets = "10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 224.0.0.0/4 255.255.255.255"
    static let cliLink = "/usr/local/bin/anonsurf-mac"
}

/// Path of this executable with symlinks resolved (so /usr/local/bin/anonsurf-mac
/// resolves into the app bundle).
var selfPath: String {
    (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
        .resolvingSymlinksInPath().path
}

// MARK: - logging

enum Level { case info, warn, progress }

enum Log {
    static let color = isatty(STDOUT_FILENO) != 0
    static func info(_ m: String) { emit(.info, m) }
    static func warn(_ m: String) { emit(.warn, m) }
    static func emit(_ l: Level, _ m: String) {
        let (g, y, r) = color ? ("\u{1B}[32m", "\u{1B}[33m", "\u{1B}[0m") : ("", "", "")
        switch l {
        case .info: print("\(g)[*]\(r) \(m)")
        case .warn: FileHandle.standardError.write(Data("\(y)[!]\(r) \(m)\n".utf8))
        case .progress:
            if color { print("\r    \(m)   ", terminator: ""); fflush(stdout) }
        }
    }
}

struct EngineError: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { description = m }
}

// MARK: - process helpers

struct ShResult {
    let status: Int32, out: String, err: String
    var ok: Bool { status == 0 }
    var all: String { out + err }
}

@discardableResult
func sh(_ exe: String, _ args: [String] = [], input: String? = nil, detach: Bool = false) -> ShResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    // A daemonising child (tor) must not hold our pipes open.
    if detach {
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return ShResult(status: -1, out: "", err: "\(error)") }
        p.waitUntilExit()
        return ShResult(status: p.terminationStatus, out: "", err: "")
    }
    let o = Pipe(), e = Pipe(), i = Pipe()
    p.standardOutput = o
    p.standardError = e
    p.standardInput = input == nil ? FileHandle.nullDevice : i
    do { try p.run() } catch { return ShResult(status: -1, out: "", err: "\(error)") }
    if let input {
        i.fileHandleForWriting.write(Data(input.utf8))
        try? i.fileHandleForWriting.close()
    }
    var od = Data()
    let g = DispatchGroup()
    g.enter()
    DispatchQueue.global().async { od = o.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    let ed = e.fileHandleForReading.readDataToEndOfFile()
    g.wait()
    p.waitUntilExit()
    return ShResult(status: p.terminationStatus,
                    out: String(decoding: od, as: UTF8.self),
                    err: String(decoding: ed, as: UTF8.self))
}

private let fm = FileManager.default

private func write(_ s: String, to path: String, mode: Int = 0o644) throws {
    do { try s.write(toFile: path, atomically: true, encoding: .utf8) }
    catch { throw EngineError("cannot write \(path): \(error.localizedDescription)") }
    try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
}

// MARK: - engine

struct SurfState: Codable, Equatable {
    var active = false
    var tor = false
    var proxies = false
    var stale = false
}

struct ExitInfo: Decodable, Equatable {
    var IsTor: Bool
    var IP: String
}

enum Engine {

    // ---------------------------------------------------------------- tor user

    static func torUID() -> String? {
        let r = sh("/usr/bin/dscl", [".", "-read", "/Users/\(Cfg.torUser)", "UniqueID"])
        guard r.ok else { return nil }
        return r.out.split(separator: " ").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func usedIDs(_ path: String, _ attr: String) -> Set<String> {
        let r = sh("/usr/bin/dscl", [".", "-list", path, attr])
        return Set(r.out.split(separator: "\n").compactMap { $0.split(separator: " ").last.map(String.init) })
    }

    static func ensureTorUser() throws {
        if torUID() != nil { return }
        let used = usedIDs("/Users", "UniqueID").union(usedIDs("/Groups", "PrimaryGroupID"))
        guard let id = (400...499).map(String.init).first(where: { !used.contains($0) }) else {
            throw EngineError("no free system UID in 400-499 for \(Cfg.torUser)")
        }
        Log.info("Creating hidden system user \(Cfg.torUser) (uid \(id))")
        let g = "/Groups/\(Cfg.torUser)", u = "/Users/\(Cfg.torUser)"
        let steps: [[String]] = [
            [g], [g, "PrimaryGroupID", id], [g, "RealName", "AnonSurf Tor"], [g, "Password", "*"],
            [u], [u, "UniqueID", id], [u, "PrimaryGroupID", id], [u, "RealName", "AnonSurf Tor"],
            [u, "UserShell", "/usr/bin/false"], [u, "NFSHomeDirectory", "/var/empty"],
            [u, "Password", "*"], [u, "IsHidden", "1"],
        ]
        for s in steps {
            let r = sh("/usr/bin/dscl", [".", "-create"] + s)
            if !r.ok { throw EngineError("dscl -create \(s.joined(separator: " ")) failed: \(r.all)") }
        }
    }

    // ---------------------------------------------------------------- tor

    static func findTor() throws -> String {
        let env = ProcessInfo.processInfo.environment["TOR_BIN"]
        for t in [env, "/opt/homebrew/bin/tor", "/usr/local/bin/tor"].compactMap({ $0 })
        where fm.isExecutableFile(atPath: t) { return t }
        throw EngineError("tor not found. Install it with: brew install tor")
    }

    static func torrcText() -> String {
        """
        # Generated by \(Cfg.prog); edits are overwritten on start. Use \(Cfg.torrcD)/*.conf.
        User \(Cfg.torUser)
        DataDirectory \(Cfg.torData)
        PidFile \(Cfg.pidFile)
        RunAsDaemon 1
        Log notice file \(Cfg.logFile)
        SocksPort 127.0.0.1:\(Cfg.socksPort)
        HTTPTunnelPort 127.0.0.1:\(Cfg.httpTunnelPort)
        DNSPort 127.0.0.1:\(Cfg.dnsPort)
        ControlPort 127.0.0.1:\(Cfg.controlPort)
        CookieAuthentication 1
        CookieAuthFile \(Cfg.cookieFile)
        ClientUseIPv4 1
        ClientUseIPv6 0
        AvoidDiskWrites 1
        %include \(Cfg.torrcD)

        """
    }

    static func writeTorrc() throws {
        for d in [Cfg.stateDir, Cfg.torrcD, Cfg.torData] {
            try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Cfg.stateDir)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Cfg.torrcD)
        sh("/usr/sbin/chown", ["-R", "\(Cfg.torUser):\(Cfg.torUser)", Cfg.torData])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Cfg.torData)
        try write(torrcText(), to: Cfg.torrc)
    }

    static func torCtl(_ command: String) -> String? {
        guard let cookie = fm.contents(atPath: Cfg.cookieFile) else { return nil }
        let hex = cookie.map { String(format: "%02x", $0) }.joined()
        let r = sh("/usr/bin/nc", ["-w", "5", "127.0.0.1", String(Cfg.controlPort)],
                   input: "AUTHENTICATE \(hex)\r\n\(command)\r\nQUIT\r\n")
        return r.out
    }

    static func torPID() -> Int32? {
        if let s = try? String(contentsOfFile: Cfg.pidFile, encoding: .utf8),
           let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)), kill(pid, 0) == 0 {
            return pid
        }
        guard let uid = torUID() else { return nil }
        let r = sh("/usr/bin/pgrep", ["-U", uid, "-x", "tor"])
        return r.out.split(separator: "\n").first.flatMap { Int32($0) }
    }

    static func bootstrapProgress() -> Int? {
        guard let reply = torCtl("GETINFO status/bootstrap-phase"),
              let range = reply.range(of: #"PROGRESS=(\d+)"#, options: .regularExpression) else { return nil }
        return Int(reply[range].dropFirst("PROGRESS=".count))
    }

    static func startTor() throws {
        let tor = try findTor()
        try writeTorrc()
        let v = sh(tor, ["--verify-config", "-f", Cfg.torrc])
        if !v.ok { throw EngineError("tor rejected \(Cfg.torrc); run: \(tor) --verify-config -f \(Cfg.torrc)") }
        Log.info("Starting Tor (\(tor)) as \(Cfg.torUser)")
        if !sh(tor, ["-f", Cfg.torrc, "--quiet"], detach: true).ok {
            throw EngineError("tor failed to start; see \(Cfg.logFile)")
        }
        let deadline = Date().addingTimeInterval(Cfg.bootstrapTimeout)
        while Date() < deadline {
            let p = bootstrapProgress()
            if p == 100 {
                if Log.color { print("") }
                Log.info("Tor bootstrapped")
                return
            }
            Log.emit(.progress, "bootstrapping... \(p ?? 0)%")
            Thread.sleep(forTimeInterval: 2)
        }
        if Log.color { print("") }
        let tail = sh("/usr/bin/tail", ["-5", Cfg.logFile]).out
        throw EngineError("Tor did not bootstrap within \(Int(Cfg.bootstrapTimeout))s. Last log lines:\n\(tail)")
    }

    static func stopTor() {
        if let pid = torPID() {
            Log.info("Stopping Tor (pid \(pid))")
            kill(pid, SIGTERM)
            for _ in 0..<10 where kill(pid, 0) == 0 { Thread.sleep(forTimeInterval: 0.5) }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
        try? fm.removeItem(atPath: Cfg.pidFile)
    }

    // ---------------------------------------------------------------- pf

    static func pfRulesText(uid: String, blockLAN: Bool) -> String {
        var r = [
            "# \(Cfg.prog) kill switch: only Tor (\(Cfg.torUser), uid \(uid)) may reach the internet.",
            "pass quick on lo0 all",
            "pass out quick inet proto tcp user \(uid) keep state",
            "pass out quick inet proto udp from any port 68 to any port 67 keep state",
        ]
        if !blockLAN {
            r.append("pass out quick inet to { \(Cfg.lanNets) } keep state")
            r.append("pass out quick inet6 to { fe80::/10 ff02::/16 } keep state")
        }
        r.append("block return out quick inet all")
        r.append("block return out quick inet6 all")
        return r.joined(separator: "\n") + "\n"
    }

    static func pfOn(uid: String, blockLAN: Bool) throws {
        try write(pfRulesText(uid: uid, blockLAN: blockLAN), to: Cfg.pfRules)
        // Our anchor hangs off com.apple/*, which the stock /etc/pf.conf declares.
        if !sh("/sbin/pfctl", ["-sr"]).out.contains("anchor \"com.apple/*\"") {
            Log.info("Loading stock /etc/pf.conf so the com.apple anchor point exists")
            let r = sh("/sbin/pfctl", ["-q", "-f", "/etc/pf.conf"])
            if !r.ok { throw EngineError("could not load /etc/pf.conf: \(r.all)") }
        }
        let r = sh("/sbin/pfctl", ["-q", "-a", Cfg.pfAnchor, "-f", Cfg.pfRules])
        if !r.ok { throw EngineError("could not load pf rules: \(r.all)") }
        let e = sh("/sbin/pfctl", ["-E"]).all
        if let line = e.split(separator: "\n").first(where: { $0.hasPrefix("Token") }),
           let token = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) {
            try? write(token, to: Cfg.pfToken)
        }
        // Drop existing connections so they cannot carry on outside Tor.
        sh("/sbin/pfctl", ["-q", "-F", "states"])
        Log.info("Kill switch on (pf anchor \(Cfg.pfAnchor))")
    }

    static func pfOff() {
        sh("/sbin/pfctl", ["-q", "-a", Cfg.pfAnchor, "-F", "all"])
        if let t = try? String(contentsOfFile: Cfg.pfToken, encoding: .utf8) {
            sh("/sbin/pfctl", ["-q", "-X", t.trimmingCharacters(in: .whitespacesAndNewlines)])
            try? fm.removeItem(atPath: Cfg.pfToken)
        }
        Log.info("Kill switch off")
    }

    static func pfActive() -> Bool {
        sh("/sbin/pfctl", ["-a", Cfg.pfAnchor, "-sr"]).out.contains("block return out")
    }

    // ---------------------------------------------------------------- network

    static let ns = "/usr/sbin/networksetup"

    static func services() -> [String] {
        sh(ns, ["-listallnetworkservices"]).out
            .split(separator: "\n").dropFirst()
            .map(String.init).filter { !$0.isEmpty && !$0.hasPrefix("*") }
    }

    /// (enabled, server, port) from -getsocksfirewallproxy / -getsecurewebproxy.
    static func proxyState(_ cmd: String, _ svc: String) -> [String] {
        var e = "", s = "", p = ""
        for line in sh(ns, [cmd, svc]).out.split(separator: "\n") {
            let kv = line.components(separatedBy: ": ")
            guard kv.count >= 2 else { continue }
            let v = kv.dropFirst().joined(separator: ": ")
            switch kv[0] { case "Enabled": e = v; case "Server": s = v; case "Port": p = v; default: break }
        }
        return [e, s, p]
    }

    static func saveNetwork() throws {
        if fm.fileExists(atPath: Cfg.netState) { return }   // keep the original across restarts
        var lines: [String] = []
        for svc in services() {
            var dns = sh(ns, ["-getdnsservers", svc]).out
                .split(separator: "\n").joined(separator: " ")
            if dns.contains("aren't any") || dns.isEmpty { dns = "Empty" }
            let fields = [svc, dns] + proxyState("-getsocksfirewallproxy", svc)
                                     + proxyState("-getsecurewebproxy", svc)
            lines.append(fields.joined(separator: "\t"))
        }
        try write(lines.joined(separator: "\n") + "\n", to: Cfg.netState)
    }

    static func applyNetwork() {
        for svc in services() {
            sh(ns, ["-setdnsservers", svc, "127.0.0.1"])
            sh(ns, ["-setsocksfirewallproxy", svc, "127.0.0.1", String(Cfg.socksPort), "off"])
            sh(ns, ["-setsocksfirewallproxystate", svc, "on"])
            sh(ns, ["-setsecurewebproxy", svc, "127.0.0.1", String(Cfg.httpTunnelPort), "off"])
            sh(ns, ["-setsecurewebproxystate", svc, "on"])
        }
        Log.info("System SOCKS/HTTPS proxies and DNS now point at Tor")
    }

    private static func restoreProxy(_ set: String, _ setState: String, _ svc: String, _ f: ArraySlice<String>) {
        let v = Array(f)
        if v.count == 3, v[0] == "Yes", !v[1].isEmpty {
            sh(ns, [set, svc, v[1], v[2], "off"])
            sh(ns, [setState, svc, "on"])
        } else {
            sh(ns, [setState, svc, "off"])
        }
    }

    static func restoreNetwork() {
        guard let text = try? String(contentsOfFile: Cfg.netState, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            let f = line.components(separatedBy: "\t")
            guard f.count == 8, !f[0].isEmpty else { continue }
            let svc = f[0]
            sh(ns, ["-setdnsservers", svc] + f[1].split(separator: " ").map(String.init))
            restoreProxy("-setsocksfirewallproxy", "-setsocksfirewallproxystate", svc, f[2...4])
            restoreProxy("-setsecurewebproxy", "-setsecurewebproxystate", svc, f[5...7])
        }
        try? fm.removeItem(atPath: Cfg.netState)
        Log.info("Original proxy and DNS settings restored")
    }

    static func flushDNS() {
        sh("/usr/bin/dscacheutil", ["-flushcache"])
        sh("/usr/bin/killall", ["-HUP", "mDNSResponder"])
    }

    // ---------------------------------------------------------------- unprivileged

    /// Reads state without root: world-readable files and the process table.
    static func state() -> SurfState {
        var s = SurfState()
        s.active = fm.fileExists(atPath: Cfg.activeFlag)
        s.proxies = fm.fileExists(atPath: Cfg.netState)
        if let uid = torUID() {
            s.tor = sh("/usr/bin/pgrep", ["-U", uid, "-x", "tor"]).ok
        }
        s.stale = s.active && !s.tor
        return s
    }

    static func torCheckRaw() -> String {
        sh("/usr/bin/curl", ["-s", "-m", "20", "--socks5-hostname", "127.0.0.1:\(Cfg.socksPort)",
                             "https://check.torproject.org/api/ip"]).out
    }

    static func torCheck() -> ExitInfo? {
        try? JSONDecoder().decode(ExitInfo.self, from: Data(torCheckRaw().utf8))
    }

    // ---------------------------------------------------------------- privileged

    static func start(blockLAN: Bool) throws {
        if fm.fileExists(atPath: Cfg.activeFlag) {
            throw EngineError("AnonSurf already looks active. Use: \(Cfg.prog) restart (or stop)")
        }
        _ = try findTor()
        try ensureTorUser()
        guard let uid = torUID() else { throw EngineError("could not resolve uid of \(Cfg.torUser)") }
        let busy = sh("/usr/sbin/lsof", ["-nP", "-iUDP:\(Cfg.dnsPort)", "-iTCP:\(Cfg.dnsPort)", "-sTCP:LISTEN"]).out
        if busy.contains("127.0.0.1") {
            throw EngineError("something is already listening on 127.0.0.1:\(Cfg.dnsPort)")
        }
        try? fm.createDirectory(atPath: Cfg.stateDir, withIntermediateDirectories: true)
        try write(String(Int(Date().timeIntervalSince1970)), to: Cfg.activeFlag)
        do {
            try pfOn(uid: uid, blockLAN: blockLAN)
            try startTor()
            try saveNetwork()
            applyNetwork()
            flushDNS()
        } catch {
            Log.warn("start failed, rolling back: \(error)")
            stop()
            throw error
        }
        Log.info("AnonSurf is active. Apps that ignore the system proxy are blocked, not leaked.")
        let r = torCheckRaw()
        if !r.isEmpty { Log.info("Tor check: \(r)") }
    }

    static func stop() {
        restoreNetwork()
        pfOff()
        stopTor()
        flushDNS()
        try? fm.removeItem(atPath: Cfg.activeFlag)
        Log.info("AnonSurf stopped. Direct connections are allowed again.")
    }

    /// Prints a human-readable status; returns true if fully active.
    @discardableResult
    static func status() -> Bool {
        let active = fm.fileExists(atPath: Cfg.activeFlag)
        let pid = torPID()
        let pf = pfActive()
        pf ? Log.info("Kill switch:  on") : Log.warn("Kill switch:  off")
        if let pid {
            Log.info("Tor:          running (pid \(pid), bootstrap \(bootstrapProgress().map(String.init) ?? "?")%)")
        } else {
            Log.warn("Tor:          not running")
        }
        fm.fileExists(atPath: Cfg.netState) ? Log.info("Proxies/DNS:  set to Tor") : Log.warn("Proxies/DNS:  normal")
        if active && (pid == nil || !pf) {
            Log.warn("State is inconsistent (after a reboot or a crash?). Run: sudo \(Cfg.prog) stop")
        }
        if pid != nil {
            let r = torCheckRaw()
            r.isEmpty ? Log.warn("Tor check:    no answer") : Log.info("Tor check:    \(r)")
        }
        return active && pid != nil && pf
    }

    static func changeID() throws {
        guard torPID() != nil else { throw EngineError("Tor is not running") }
        // Expect "250 OK" for AUTHENTICATE and again for SIGNAL.
        guard let r = torCtl("SIGNAL NEWNYM"), r.components(separatedBy: "250 OK").count >= 3 else {
            throw EngineError("Tor refused NEWNYM (it is rate-limited to once every ~10s)")
        }
        Log.info("New Tor circuits requested. New connections will use them.")
    }

    static func installCLI() throws {
        try? fm.createDirectory(atPath: "/usr/local/bin", withIntermediateDirectories: true)
        try? fm.removeItem(atPath: Cfg.cliLink)
        do { try fm.createSymbolicLink(atPath: Cfg.cliLink, withDestinationPath: selfPath) }
        catch { throw EngineError("cannot create \(Cfg.cliLink): \(error.localizedDescription)") }
        Log.info("Linked \(Cfg.cliLink) -> \(selfPath)")
    }

    /// True if `anonsurf-mac` on a usual PATH directory resolves to this binary
    /// (our own install-cli link, or the one the Homebrew cask creates).
    static var cliInstalled: Bool {
        [Cfg.cliLink, "/opt/homebrew/bin/anonsurf-mac"].contains { path in
            fm.fileExists(atPath: path) &&
                URL(fileURLWithPath: path).resolvingSymlinksInPath().path == selfPath
        }
    }

    static func uninstall() {
        stop()
        if torUID() != nil {
            Log.info("Removing user and group \(Cfg.torUser)")
            sh("/usr/bin/dscl", [".", "-delete", "/Users/\(Cfg.torUser)"])
            sh("/usr/bin/dscl", [".", "-delete", "/Groups/\(Cfg.torUser)"])
        }
        try? fm.removeItem(atPath: Cfg.stateDir)
        Log.info("Removed \(Cfg.stateDir)")
        if let dest = try? fm.destinationOfSymbolicLink(atPath: Cfg.cliLink), dest == selfPath {
            try? fm.removeItem(atPath: Cfg.cliLink)
            Log.info("Removed \(Cfg.cliLink)")
        }
    }
}
