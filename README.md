# AutoMount

A small macOS menu bar app that finds every SMB file server on your local network and keeps its shares mounted.

- **Finds servers** through Bonjour (`_smb._tcp`, plus `_afpovertcp._tcp` for AFP-only servers) and skips this Mac.
- **Mounts every share** it can reach, in `/Volumes` like Finder does. It does this at launch, after waking from sleep, when the network changes, and every few minutes.
- **No password prompts in the background.** Logins come from your login Keychain, where Finder already saves them. If a login fails, the server is flagged in the menu and left alone for 30 minutes, so retries can't trigger a NAS's auto-block for failed logins.
- **Shows everything in the menu bar**: what's mounted (Open in Finder, Unmount), what's not connected (Connect), and servers that need a login.
- **Settings**: open at login, auto-mount on/off, rescan on network change, rescan interval, ignored servers, an auto-mount toggle for each share, and a username and password for each server or share.

> **AFP:** macOS 27 no longer has an AFP client, so AFP-only servers are listed but can't be mounted. Most NAS models can serve SMB alongside AFP.

## Requirements

- macOS 14 or later (tested on macOS 27)
- Xcode or the Swift 5.10+ command line tools to build

## Build & install

```sh
git clone https://github.com/CR34L/automount.git
cd automount
scripts/build-app.sh --install   # builds, copies to /Applications and launches
```

`scripts/build-app.sh` without `--install` only builds `build/AutoMount.app`. The app is ad-hoc signed. If Gatekeeper complains, right-click it and choose **Open**. The first time it runs, macOS asks for permission to use the local network. Allow it, or no servers will be found.

To start it at login, turn on **Open at Login** in the menu or in Settings.

## How logins work

| Where | Stored as | Used for |
|---|---|---|
| Server login (Settings → Servers & Shares → Login…, or menu → ⚠︎ server → Log In…) | Standard SMB internet password in the login Keychain, the same kind Finder saves | Listing shares and mounting every share on that server |
| Share login (… → Share Login…) | Generic password `io.github.cr34l.automount.share` in the login Keychain | Mounting that one share with a different account |
| No login | Guest | Servers that allow guest access |

Usernames you enter are kept in the app's preferences (`io.github.cr34l.automount`). Passwords live only in the Keychain.

## Command line check

```sh
build/AutoMount.app/Contents/MacOS/AutoMount --status
```

This scans once, prints each server, its login user and its shares (● mounted, ○ not connected), and exits without mounting anything.

## Uninstall

Turn off **Open at Login**, quit the app, delete `/Applications/AutoMount.app`, and optionally run `defaults delete io.github.cr34l.automount`.

## Info

- Version 0.1.0. Requires macOS 14 or later, tested on macOS 27.
- Bundle ID: `io.github.cr34l.automount`
- Issues and feature requests: https://github.com/CR34L/automount/issues
- The menu's **About AutoMount** and Settings → General → About show the version and copyright.

## License & copyright

Copyright © 2026 CR34L.
Released under the [MIT License](LICENSE).
