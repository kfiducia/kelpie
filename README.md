# Kelpie

An unofficial [Herdr](https://herdr.dev) client for iPhone and iPad: the agents that need you, answered from the lock screen or the list, and a terminal that feels local. It talks to the open `herdr-core` on your machines directly, over SSH. Not affiliated with the Herdr project.

## Try it

**[Join the TestFlight beta](https://testflight.apple.com/join/dBa61AmA)** (iPhone and iPad, iOS 26). You need a
Mac (or other machine) running Herdr, reachable over SSH; Kelpie walks you through adding it.
Notifications also need [our herdr-app fork](https://github.com/kfiducia/herdr-app) on that Mac. No accounts, no
analytics: see the [privacy policy](PRIVACY.md).

## How it differs from other Herdr phone clients

There's an official app and several open-source ones (Heeler, herdr-ios, herdr-plus, and herdr-mobile forks). What Kelpie adds, as far as their own pages said on 2026-12-16:

- **Answer from the lock screen.** Approve, deny or reply to an agent from the notification, without opening the app.
- **Answers that can't land in the wrong place.** A reply goes in only if the agent still shows the exact dialog you saw.
- **Post-quantum by default.** The SSH key exchange, the login key (sealed in the Secure Enclave behind Face ID) and the push payloads all use post-quantum cryptography.
- **Push that reaches only your phone.** Pushes go through a small relay that holds Apple's push key. A phone registers with App Attest and gets a send token that can reach only that phone; the relay never sees notification text.
- **Marks that match the desktop.** Unread, snooze, park and mute are shared with Herdr on the desktop through terminal labels.

Push needs our desktop fork, [kfiducia/herdr-app](https://github.com/kfiducia/herdr-app), on your Macs; without it you still get the list, chat and terminal.

## What it does

- **Needs you first.** One list across every machine, most urgent first: waiting on you (approve, deny, pick a menu option or reply right from the row), errors, finished, working, idle. Finished agents show their final answer. Group it by status or by the desk's spaces.
- **Marks that match the desktop.** Mark unread, snooze, park and mute, stored as terminal labels (`fleet.unread`, `fleet.snooze`, `fleet.settled`, `herdr.mute`), so the phone and Herdr on the desktop agree. Parked and snoozed agents fold into one section, still a tap away.
- **Quick commands.** Type `/` for `/close`, `/snooze 1h`, `/park`, `/mute` and the rest. Any other `/command` (`/compact`, `/clear`…) goes to the agent, never into a dialog that's waiting.
- **Terminal.** A full terminal (SwiftTerm) with local echo, quick keys, pinch to zoom and image paste. By default it fits the phone, resizing the desk's pane while you're connected; "Keep the desk's size" in ⋯ shows the desk's own grid instead, without resizing it. Drag down into the keyboard to put it away.
- **Chat.** Claude Code agents can open as a readable conversation built from their transcript, with tool calls and sub-agents folded. Switch between it and the terminal at any time.
- **Sessions.** Start one (Claude Code, Codex, a shell or a command) in a desktop space, close one, or show one on the Mac you're at ("Show on Mac").
- **Push.** Encrypted notifications from our desktop herdr-app fork when nobody is at any Mac, with Approve/Deny on the lock screen, the final answer in "done" pushes, and notes from scripts and agents (herdr-app's `notification.show`, e.g. from `herdr-ask`).
- **At a glance.** Home and Lock Screen widgets and a Live Activity: "N need you · N working · N done".
- **Setup.** Add one machine by hand. The phone then offers the machines it already knows, and puts its key on them through it. Claude plan usage (5-hour and weekly) shows at the top, as on the desktop.

## How it fits together

```text
iPhone ──ssh──▶ hc connect (framed JSON-RPC: calls, the event feed and terminals on one session) ──▶ herdr-core on each machine
   ▲
   └── APNs ◀── our desktop herdr-app fork (kfiducia/herdr-app, branch main), when you aren't at any Mac
```

- **One SSH session per machine.** `FramedClient` carries calls, the `events.subscribe` feed and attached terminals as channels, with per-channel flow control. Each machine connects on its own, so one that's asleep never holds the others up.
- **One row per agent.** Every core also lists the agents on machines it reaches (`studio/t5x`). `Reach.dedupe` keeps one row per agent (`core/tN`): from its own machine while connected, else from one that still reaches it.
- **Answering is checked.** Enter goes to whatever dialog is up now, so `answer(_:to:)` reads the terminal first. It types only if the agent still shows the exact dialog you saw: same turn, same status change time (`status_ms`), same record, kind and message. Approve/deny only go to `permission` dialogs, and replies only to `question` dialogs. Each dialog is answered at most once. What remains: herdr-core holds keys until about 3 s of quiet, and holds a reply while someone types at the desk (up to 60 s), so a dialog can still change in that time.
- **Post-quantum by default.**
  - The SSH key exchange is `mlkem768x25519-sha256` only.
  - The login key is ML-DSA-44 + Ed25519, with a P-384 fallback, sealed by an ML-KEM-1024 key in the Secure Enclave behind Face ID.
  - Push payloads are sealed to the phone's ML-KEM-1024 notify key, so Apple carries only ciphertext. The exception is Live Activity updates, which iOS can't decrypt: they carry counts only.
- **The desktop and the phone share a contract** for labels, push payloads and presence (kept outside this repo; the parts the phone relies on are documented in the code: `AgentLabels.swift`, `Push.swift`, `Presence.swift` in `Sources/HerdrKit`). The phone tells the agent's Mac what it's showing (`herdr-mobile-presence`), so the Mac can stay quiet about it. It reads each Mac's `herdr-app-presence`: which Mac you used last, for Show on Mac, and which agent each Mac has in front, once the desktop writes that, so the phone stays quiet in turn.

## Layout

| Path | What |
| --- | --- |
| `Sources/HerdrKit` | Protocol client, SSH transport and the pure logic: attention, marks, commands, transcripts, plan usage, presence, push sealing. Shared by the app and its extensions. |
| `Sources/kelpie-push` | The reference push sender (macOS command line): seals a message to each phone in `herdr-mobile-devices` and sends it to APNs. herdr-app's Rust sender must produce exactly what this produces; also handy for testing notifications. |
| `Sources/CLibcrux` | Vendored ML-DSA-44 (from OpenSSH, with its NOTICE), for the login key. |
| `App/Sources` | The iOS app (SwiftUI): list, terminal, chat, setup, actions. |
| `Notify` | Notification service extension: decrypts each push and sets the real text and buttons. |
| `Widgets` | Home/Lock Screen widgets and the Live Activity, from the snapshot in the App Group `group.com.kfiducia.kelpie`. |
| `Shared` | Source compiled into both the app and the widget extension (`HerdrActivityAttributes`). |
| `Tests/HerdrKitTests` | Unit tests (recorded feeds, fixtures), plus live probes against a real core. |
| `scripts` | `device.sh` (development build onto a phone), `release-build.sh` / `release-upload.sh` (TestFlight from a tagged release branch). |

## Test

```sh
swift test                    # unit tests
HERDR_LIVE=1 swift test       # also against this Mac's herdr-core, read-only (LiveCore, FramedClient)
HERDR_PROBE=1 swift test      # live probes (below)
```

What the probes do:
- Some start throwaway terminals on this Mac's core and remove them afterwards.
- The others only read: the event feed, and the transcripts of Claude Code agents running here.
- No probe types into a terminal it didn't start.

The SSH tests need a local sshd and are gated on `HERDR_SSH_TEST_DIR`, `HERDR_SSH_TEST_PORT`, `HERDR_SSH_CLASSIC_PORT` and `HERDR_SSH_FULLPQ_PORT` (see `LiveSSHTests.swift`).

## Build

- **Toolchain:** Xcode with the iOS 26 SDK, and Swift 6.2.
- **Project:** `Kelpie.xcodeproj` isn't committed. Run `xcodegen generate` first (`nix shell nixpkgs#xcodegen`), then `xcodebuild … -skipPackagePluginValidation`. The scripts show the full lines.
- **Pinned forks:** SwiftTerm and swift-nio-ssh are our own forks, pinned to revisions.
- **Signing:** `scripts/device.sh` and the release scripts sign with the App Store Connect API key, read from a secrets manager at run time (team 98HL9432XR, bundle `com.kfiducia.kelpie`). The widgets also need the App Group `group.com.kfiducia.kelpie` registered for the app and both extensions.
- **Releases:** `scripts/release-build.sh` builds only from a clean `release/x.y.z` branch at its pushed head. Tag that exact commit by hand (a signed `v<x.y.z>+<build>`). TestFlight takes only that build.

## Setup notes

- **Every machine needs OpenSSH 9.9 or later,** for the post-quantum key exchange, and an Ed25519, P-384 or P-521 host key. P-256 host keys are refused.
- **Re-enrolling Face ID makes the phone's key unusable.** Make a new one under Add a machine, then authorize it again everywhere. One machine authorized by hand can add the rest.

## Building your own copy

The project is set up for the maintainer's Apple team, so a copy built under another team needs
these changed first:

- the team ID `98HL9432XR` and the `com.kfiducia.kelpie` prefix used for bundle IDs, the App Group,
  Keychain groups and the APNs topic. They appear in `project.yml`, the three `.entitlements` files,
  the app and HerdrKit sources, the scripts, `Sources/kelpie-push`, the relay's `wrangler.jsonc`
  (`APP_ID`, `APNS_TEAM_ID`, `APNS_TOPIC`) and the tests; find them all with
  `grep -rnF -e 98HL9432XR -e com.kfiducia.kelpie .`;
- the push relay. `PushRelay.baseURL` (`Sources/HerdrKit/PushRelay.swift`) points at the
  maintainer's relay, which accepts only this app's App Attest identity, so a copy with another team
  or bundle ID can't register there. Deploy your own (`relay/README.md`) and point `baseURL` at it.

## License

Apache License 2.0 (`LICENSE`). Third-party code, fonts and the icon's source are listed in `NOTICE`.
