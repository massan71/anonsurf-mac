# anonsurf-mac

A macOS take on [ParrotSec/anonsurf](https://github.com/ParrotSec/anonsurf): one switch routes the Mac's traffic through Tor, and a kill switch blocks anything that would bypass it. It is one app, `AnonSurf.app`. Opened normally it's a menu bar app; run from a terminal with a command, the same binary is the `anonsurf-mac` command-line tool.

## How it works (and how it differs from anonsurf)

On Linux, anonsurf redirects all packets into Tor with iptables. Homebrew's Tor can't do that on macOS (`TransPort is disabled in this build`), so anonsurf-mac does this instead:

1. **Kill switch (pf).** It loads the pf anchor `com.apple/anonsurf`. The anchor blocks all outbound IPv4 and IPv6 traffic except:
   - loopback;
   - DHCP;
   - TCP from the hidden system user `_anonsurf`, which Tor runs as;
   - local networks, unless you start it with `--block-lan`.

   It also drops existing connections, as anonsurf does.
2. **Tor** runs as `_anonsurf` with a SOCKS port (9060), an HTTPS tunnel port (9062), DNS on 127.0.0.1:53 and a control port (9061).
3. **System settings.** Every network service's SOCKS proxy, HTTPS proxy and DNS server are pointed at Tor. The original settings are saved and restored on `stop`.

**What you get:** apps that use the system proxy, such as Safari, Chrome, most Electron apps and `URLSession`, go through Tor. Apps that ignore it get blocked instead of leaking. DNS goes through Tor. Plain-HTTP-proxy and UDP traffic (QUIC, games, VoIP, NTP) is blocked.

Tor carries traffic; it doesn't make you anonymous by itself. Logged-in accounts, browser fingerprinting and iCloud sync still identify you. For browsing, Tor Browser is the safer choice.

## Install with Homebrew

```bash
brew install --cask massan71/tap/anonsurf-mac
```

This installs `AnonSurf.app` in /Applications, the `anonsurf-mac` command, and the `tor` formula it depends on. It's a universal build (Apple silicon and Intel) for macOS 13 or later.

AnonSurf is ad-hoc signed and not notarized by Apple, so the cask removes the quarantine flag after installing; otherwise Gatekeeper would refuse to open it.

Update with `brew upgrade --cask anonsurf-mac`. To remove it completely, run `sudo anonsurf-mac uninstall` first; that restores your network settings and deletes the `_anonsurf` user and `/var/db/anonsurf-mac`. Then run `brew uninstall --cask anonsurf-mac`.

## Build from source

Requirements: macOS 13 or later, `brew install tor`, and the Xcode command-line tools.

```bash
./build.sh
```

```bash
cp -R build/AnonSurf.app /Applications/
```

```bash
sudo /Applications/AnonSurf.app/Contents/MacOS/AnonSurf install-cli
```

The last command links `/usr/local/bin/anonsurf-mac` to the app's binary. The app's menu also offers **Install command-line tool…**. Install the app before linking it, because the link points at the app's current location.

`scripts/release.sh` builds the universal app, publishes a GitHub release and updates the cask in [massan71/homebrew-tap](https://github.com/massan71/homebrew-tap) when that repository is checked out next to this one.

Sources are in `Sources/`: `Engine.swift` (pf, Tor, network settings), `main.swift` (command-line handling) and `MenuBar.swift` (UI). When the menu bar app needs root, it runs its own binary through the macOS administrator dialog.

## Command line

```
sudo anonsurf-mac start [--block-lan]   # kill switch + Tor + proxies/DNS
sudo anonsurf-mac stop                  # restore everything
sudo anonsurf-mac restart
sudo anonsurf-mac status
sudo anonsurf-mac changeid              # new Tor circuits
anonsurf-mac myip                       # exit IP as seen by check.torproject.org
anonsurf-mac state                      # JSON state
anonsurf-mac dry-run [--block-lan]      # print the torrc and pf rules; change nothing
anonsurf-mac gui                        # open the menu bar app
sudo anonsurf-mac install-cli           # link /usr/local/bin/anonsurf-mac
sudo anonsurf-mac uninstall             # stop, remove _anonsurf user, /var/db/anonsurf-mac and the CLI link
```

Bridges and other Tor settings go in `/var/db/anonsurf-mac/torrc.d/*.conf`. The default `obfs4` bridges also need `brew install lyrebird` and a `ClientTransportPlugin` line.

## Menu bar app

The icon shows whether you are anonymous:

| Icon | Meaning |
|---|---|
| 🟢 green shield with check | **Anonymous.** Tor is running and check.torproject.org confirms the exit is a Tor node. Checked again every 30 s. |
| 🟡 yellow shield | Starting, or Tor is running and the check hasn't finished yet. |
| 🔴 red shield with cross | Tor is stopped or unreachable. The kill switch is blocking traffic, so nothing leaks, but nothing works either. It also turns red if the exit isn't Tor. |
| 🔴 red triangle | Leftover state after a reboot or crash. **Repair** restores your settings. |
| grey shield, crossed out | Off: normal, non-anonymous connection. |

The menu shows the exit IP and when it was last verified. From the menu you can Start/Stop, get a New Identity, Check Exit IP now, Restart, and turn LAN blocking on or off. Actions that need root open the standard macOS password dialog. The app never sees the password.

## After a reboot

pf rules and Tor don't survive a reboot, but the proxy and DNS settings do. That leaves the Mac offline until you run `sudo anonsurf-mac stop`, or click **Repair** in the menu bar app.

## License

Copyright (C) 2026 Max Sangalli

AnonSurf for macOS is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License version 2, the same license as [ParrotSec/anonsurf](https://github.com/ParrotSec/anonsurf). It is distributed WITHOUT ANY WARRANTY; see [LICENSE](LICENSE) for the full text.

This is an independent reimplementation for macOS and shares no code with ParrotSec's anonsurf.
