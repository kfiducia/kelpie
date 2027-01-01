# Kelpie

An unofficial [Herdr](https://herdr.dev) client for iPhone and iPad: the agents that need you, answered from the lock screen or the list, and a terminal that feels local. It talks to the open `herdr-core` on your machines directly, over SSH. Not affiliated with the Herdr project.

## Try it

**[Join the TestFlight beta](https://testflight.apple.com/join/dBa61AmA)** (iPhone and iPad, iOS 26). You need a
Mac (or other machine) running Herdr, reachable over SSH; Kelpie walks you through adding it.
Notifications also need [our herdr-app fork](https://github.com/kfiducia/herdr-app) on that Mac. No accounts, no
analytics: see the [privacy policy](PRIVACY.md).

## Demo

No Herdr machine? "Try the demo" (on the first screen, and in the machines menu) runs the whole app on made-up agents: every state, a terminal and a chat per agent, answers that work. Nothing connects, and the real machines, key, push relay, widgets and Live Activity are never touched; the demo's own settings go to a throwaway store that is deleted when you leave.

For repeatable screenshots and simulator UI flows, launch with `-KelpieDemo` (or `KELPIE_DEMO=1`):

```sh
xcrun simctl launch booted com.kfiducia.kelpie -KelpieDemo
```

The canned desk is in `Sources/HerdrKit/Demo*.swift` (a stand-in for `hc connect`, so the real client runs against it).

## How it differs from other Herdr phone clients

There's an official app and several open-source ones (Heeler, herdr-ios, herdr-plus, and herdr-mobile forks). What Kelpie adds, as far as their own pages said on 2026-12-16:

- **Answer from the lock screen.** Approve, deny or reply to an agent from the notification, without opening the app.
- **Answers that can't land in the wrong place.** A reply goes in only if the agent still shows the exact dialog you saw.
- **Post-quantum by default.** The SSH key exchange, the login key (sealed in the Secure Enclave behind Face ID) and the push payloads all use post-quantum cryptography.
- **Push that reaches only your phone.** Pushes go through a small relay that holds Apple's push key. A phone registers with App Attest and gets a send token that can reach only that phone; the relay never sees notification text.
- **Marks that match the desktop.** Unread, snooze, park and mute are shared with Herdr on the desktop through terminal labels.

Push needs our desktop fork, [kfiducia/herdr-app](https://github.com/kfiducia/herdr-app), on your Macs; without it you still get the list, chat and terminal.

## What it does

- **Needs you first.** One list across every machine, most urgent first: waiting on you (approve, deny, pick a menu option or reply right from the row), errors, finished, working, idle. Finished agents show their final answer. Group it by status or by the desk's spaces, and sort each section newest first (the default), oldest first or by name.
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
- **Answering is checked.** Enter goes to whatever dialog is up now, so `answer(_:to:)` reads the terminal first. It types only if the agent still shows the exact dialog you saw: same turn, same status change time (`status_ms`), same record, kind and message. Approve/deny only go to `permission` dialogs, and replies only to `question` dialogs. Each dialog is answered at most once. Nothing is sent when the target is ambiguous (two waiting records, or a second menu on the screen), and a row says "Answered" only once the dialog is confirmed gone; a prompt that follows under the same status is shown with its own buttons. What remains: herdr-core holds keys until about 3 s of quiet, and holds a reply while someone types at the desk (up to 60 s), so a dialog can still change in that time.
- **Post-quantum by default.**
  - The SSH key exchange is `mlkem768x25519-sha256` only.
  - The login key is ML-DSA-44 + Ed25519, with a P-384 fallback, sealed by an ML-KEM-1024 key in the Secure Enclave behind Face ID.
  - Push payloads are sealed to the phone's ML-KEM-1024 notify key, so Apple carries only ciphertext. The exception is Live Activity updates, which iOS can't decrypt: they carry counts only.
- **The desktop and the phone share a contract** for labels, push payloads and presence (kept outside this repo; the parts the phone relies on are documented in the code: `AgentLabels.swift`, `Push.swift`, `Presence.swift` in `Sources/HerdrKit`). The phone tells the agent's Mac what it's showing (`herdr-mobile-presence`), so the Mac can stay quiet about it. It reads each Mac's `herdr-app-presence`: which Mac you used last, for Show on Mac, and which agent each Mac has in front, once the desktop writes that, so the phone stays quiet in turn.

## Layout

| Path | What |
| --- | --- |
| `Sources/HerdrKit` | Protocol client, SSH transport and the pure logic: attention, marks, commands, transcripts, plan usage, presence, push sealing. Shared by the app and its extensions. |
| `Sources/kelpie-pair`, `Sources/KelpiePairCore` | `kelpie-pair` (macOS command line): pairs a phone through a QR code and a single-use bootstrap key, and lists or revokes the phone keys it finds in `authorized_keys`. |
| `Sources/kelpie-push` | The reference push sender (macOS command line): seals a message to each phone in `herdr-mobile-devices` and sends it to APNs. herdr-app's Rust sender must produce exactly what this produces; also handy for testing notifications. |
| `Sources/CLibcrux` | Vendored ML-DSA-44 (from OpenSSH, with its NOTICE), for the login key. |
| `App/Sources` | The iOS app (SwiftUI): list, terminal, chat, setup, actions. |
| `Notify` | Notification service extension: decrypts each push and sets the real text and buttons. |
| `Widgets` | Home/Lock Screen widgets and the Live Activity, from the snapshot in the App Group `group.com.kfiducia.kelpie`. |
| `Shared` | Source compiled into both the app and the widget extension (`HerdrActivityAttributes`). |
| `Tests/HerdrKitTests` | Unit tests (recorded feeds, fixtures), plus live probes against a real core. |
| `scripts` | `device.sh` (development build onto a phone), `release-build.sh` / `release-upload.sh` (TestFlight from a tagged release branch), `publish-public.sh` (the public snapshot). |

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
- **Releases:** `scripts/release-build.sh` builds only from a clean `release/x.y.z` branch at its pushed head. Tag that exact commit by hand (a signed `v<x.y.z>+<build>`). TestFlight takes only that build. The whole process, and how this public repository is made from the private one, is in `RELEASING.md`.

## Pairing a phone

Pairing puts the phone's key on a machine without copying anything by hand. The machine shows a QR code (or a code to paste) that lets the phone in once, for two minutes, only to offer its key. The phone then shows a confirmation code, and the key is added only after you type that code on the machine.

- **On a Mac with the Herdr desktop app:** "Pair a phone..." (once that ships).
- **Otherwise, build the helper from this repository:** `swift build -c release --product kelpie-pair`, then run `.build/release/kelpie-pair` in a terminal on the machine. It needs macOS for now; Linux is planned.
- **On the phone:** Add a machine, then scan the code, or Paste code. "Enter by hand" is still there: it shows the phone's key line and the command to add it yourself.

What `kelpie-pair` does on screen:

1. It checks the Mac (your login shell finds `hc`, the modes of `~/.ssh`) and logs in to its own sshd the way the phone will.
2. It shows the code with a countdown. `n` makes a new code, `q` quits.
3. When a phone uses the code, it says what the phone calls itself and which keys it offers, and asks for the code the phone shows. Enter alone declines; after three wrong codes nothing is added.
4. "Device paired" lists the lines it added. `r` removes them again at once; any other key finishes.

| Command | What it does |
| --- | --- |
| `kelpie-pair` | Pairs a phone with a QR code in the terminal. |
| `kelpie-pair --text` | Shows the code as text instead of a QR code, to paste on the phone (a headless session, or a terminal that something else can read). |
| `kelpie-pair --address A` | Puts `A` in the code instead of the addresses it finds; repeat for several. |
| `kelpie-pair --port N` | The port the phone should use, if sshd isn't on 22. |
| `kelpie-pair --no-from` | Leaves the bootstrap key's `from=` limit off, for NAT or subnet-router setups where the phone's address isn't on the machine's own networks. |
| `kelpie-pair --check` | Runs the checks and prints what a code would carry, without making one. |
| `kelpie-pair --json` | For a program that draws the screen itself, such as the desktop app (`Sources/kelpie-pair/JSON.md`). |
| `kelpie-pair list` | Lists the phone keys in `~/.ssh/authorized_keys`: the lines behind Kelpie's forced command whose comment starts `kelpie-`. For each it shows the fingerprint, the key type and the name the phone gave. It notes when the same key is also on a line it doesn't manage. Pairings in progress are listed apart. It never writes. |
| `kelpie-pair revoke SHA256:...` | Shows the Kelpie lines with that fingerprint and asks before removing them. Nothing else in the file is touched, and the old file is kept as `authorized_keys.kelpie-backup`. It refuses keys that aren't on a Kelpie line, and it warns, and exits non-zero, if the key is still on another line you must remove by hand. `--yes` skips the question, for scripts. |

## Setup notes

- **Every machine needs OpenSSH 9.9 or later,** for the post-quantum key exchange, and an Ed25519, P-384 or P-521 host key. P-256 host keys are refused.
- **A changed host key is refused,** even from a QR code: remove the machine on the phone and add it again.
- **Re-enrolling Face ID makes the phone's key unusable.** Make a new one under Add a machine, then authorize it again everywhere. One machine authorized by hand can add the rest. Face ID is asked afresh on every visit, in the foreground only, and the phone re-asks it once before it calls the key gone, so a passing refusal never tells you to throw away a good key.
- **Relay-only Macs.** Set your Macs up to push through the relay only: no APNs key in herdr-app's `push.json`. Each Mac then gets its own relay send token, which the phone can revoke at the relay when you remove that Mac, even if it can't reach the Mac. A Mac with its own APNs key pushes to the phone directly, and removing it can't revoke that: it keeps working until one of your Macs reaches it and deletes the phone's record there. The removal status in the machines menu says so.
- **Removing a Mac.** Remove takes the Mac off the phone, revokes its relay token and deletes the phone's push record there when it can. Herdr itself is unchanged: your other Macs keep it added and can still reach it. When a connected Mac still has it added, Remove also offers to unlink it from those Macs in Herdr (`machine.rm` on each). That only makes those Macs forget it; if the removed Mac added them itself, remove them there too. The phone finds the removed Mac in each list by its core id. For a Mac it hasn't connected to since this build, a match by hostname also needs that Mac's address there to be the one the phone used; otherwise it's left alone. A Mac with more than one match is skipped, and Herdr network members are never touched. Unlinking waits until the phone's push record on the removed Mac is deleted (the menu offers "Unlink now anyway" and "Cancel" meanwhile), and is kept across launches until done. The machines menu shows what's pending and what happened on each Mac. Unlinking safely needs a herdr-core whose `machine.rm` takes `ssh_only` (0.1.23 builds from 2026-12-10 on; the version number didn't change, so the phone checks `rpc.discover`). An older core with Herdr network members is left alone, since it would ignore `ssh_only`. The phone keeps each Mac's removal, alert token and pending unlink under its core id, so two Macs with the same name are handled separately once each one's core id is known and its state has moved onto it (on its first connect with this build): removing or re-adding one doesn't affect the other. A token the phone kept under a name both Macs used is left for the phone to retire once nothing uses it. Only when a Mac's core id isn't known (a herdr-core too old to say it) does the phone fall back to its name, and then it can't tell it from another Mac with that name and says so when you remove it.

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

Apache License 2.0 (`LICENSE`). Third-party code and fonts are listed in `NOTICE`; the icon (`design/app-icon.svg`) is original.
