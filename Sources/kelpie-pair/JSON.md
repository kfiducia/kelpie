# `kelpie-pair --json`

The contract between `kelpie-pair` and a program that draws the pairing screen itself (the
desktop app's "Pair a phone..." window). The helper does everything else: pre-flight, the
self-test, `authorized_keys`, the socket, the three tries and the time limits. No TTY is needed.

Both directions are UTF-8, one JSON object per line (`\n`). Unknown keys in an event are to be
ignored, so fields can be added. The helper never prints anything else on stdout.

The helper writes its own resolved path into the one-time key's forced command, which the login
shell runs, so it refuses to start from a path with whitespace, a control character, a quote, a
backslash or a shell character (`$`, backtick, `;`, `&`, `|`, parentheses, `<`, `>`, `*`, `?`,
brackets, braces, `~`, `!`, `#`). An app bundle installed under a name with a space can't run the
copy inside it: run a copy installed at a path without any, such as `/usr/local/bin`. The path is
resolved first, so a symbolic link to the copy inside the bundle doesn't help.

## Events (helper to app, stdout)

| `event` | Fields | Meaning |
| --- | --- | --- |
| `selftest` | `kt`, `login` | The self-test passed. `kt` is the bootstrap key type sshd verified (`ssh-ed25519`). `login` is the phone's key sshd will verify first: `ML-DSA-44+Ed25519`, or `P-384` when this sshd can't verify the hybrid key. Sent once. |
| `code` | `code`, `exp`, `name`, `addrs`, `port`, `user`, `notes` | Draw `code` (`KELPIE-PAIR:1:...`) as a QR code. `exp` is its expiry in Unix seconds; count down to it. `notes` are lines worth showing under it (an address left out for Tailscale SSH, the P-384 fallback). Sent again after each `fresh`. |
| `offer` | `phone`, `keys`, `attempt`, `tries` | A phone used the code. Ask for the code it shows: `A phone calling itself "<phone>" offers 2 keys (ML-DSA-44+Ed25519, P-384).` `phone` is the phone's own claim (control, bidi and zero-width characters already refused) and may be `null`; it may contain quote marks, so show it so that it can't close its own quotes (the terminal turns `"` and curly quotes inside it into `'`). `attempt` above 1 means the last code typed was wrong; `tries` is how many are allowed (3). Stop showing the QR: the code is used. |
| `busy` | `message` | A `fresh` arrived while a phone is using the code; nothing changed. |
| `paired` | `phone`, `fingerprints`, `keys`, `alreadyPresent` | The keys were added. `fingerprints` are the SHA256 fingerprints of the lines added now, `keys` their types in the same order. `alreadyPresent` counts offered keys that were already there (not added, so not revocable here). Offer Revoke and Done. Only `revoke`, `done` and `cancel` count from here; anything else is `rejected`, so a double-submitted `confirm` can't end this step. |
| `revoked` | `fingerprints`, `problem` | After `revoke`: the lines were removed, or `problem` says what went wrong (they may still be there). |
| `error` | `reason`, `message`, `canRetry` | The pairing ended without keeping keys (if a cancel came just as they were added and they couldn't be removed again, `reason` is `failed`, `message` says so and the exit status is 0). Show `message`. With `canRetry` true, offer a new code (`fresh`) or Done. `reason` is one of `preflight`, `selftest`, `declined`, `timeout`, `expired`, `phone_left`, `invalid_offer`, `used`, `failed`, `cancelled`. |
| `rejected` | `message` | A command was ignored: a line the helper couldn't read, or a command that means nothing in the current state (`confirm` with no `offer` waiting, `revoke` before `paired`, `fresh` or `confirm` after `paired`). The state is unchanged. |
| `finished` | `summary` | Last event; the helper exits next. `summary` (or `null`) is safe to show or log: it holds no secret. |

The `code` string is a secret for its two minutes: draw it, don't log it, and don't leave it on
the pasteboard.

## Commands (app to helper, stdin)

| Command | When | Effect |
| --- | --- | --- |
| `{"cmd":"confirm","code":"482913"}` | after `offer` | The code typed; spaces are ignored. `""` declines at once. Three wrong codes decline. One `confirm` per `offer` event: a second one is `rejected`. |
| `{"cmd":"fresh"}` | while a code is shown, or after an `error` with `canRetry` | Throws the code away (its line and socket are removed) and mints a new one: a new `code` event follows. Refused with `busy` once a phone is using the code. |
| `{"cmd":"revoke"}` | after `paired` | Removes exactly the lines just added, then finishes. |
| `{"cmd":"done"}` | any time | Finishes. While a code is shown or a phone waits, this cancels (the phone is declined). |
| `{"cmd":"cancel"}` | any time | Cancels and cleans up. Keys added a moment before (the right code was typed, but `paired` hasn't been sent) are removed again, though the phone may already have been told it paired; after `paired` it is the same as `done`. |
| end of input | any time | Same as `cancel`: closing the window ends the pairing and removes its line. |

## Time limits

An unused code expires after 120 s (`error` with `reason` `expired`, `canRetry` true). Once a
phone has connected, expiry no longer applies; the code must be confirmed within 90 s of the
offer (`error` `timeout`).

## Exit status

0 when keys were added and kept (or removing them failed and they may remain), 1 when nothing was
added or they were revoked, 2 for a usage error. SIGINT, SIGTERM and SIGHUP remove the line and
socket and exit with 128 plus the signal, without a `finished` event: treat the process ending
before `finished` as a cancel, and show the last line on stderr if there is one: it says when keys
that had just been added couldn't be removed.

## Example

```text
< {"event":"selftest","kt":"ssh-ed25519","login":"ML-DSA-44+Ed25519"}
< {"addrs":["studio.example.ts.net","192.0.2.10"],"code":"KELPIE-PAIR:1:...","event":"code","exp":1797604320,"name":"studio","notes":[],"port":22,"user":"person"}
< {"attempt":1,"event":"offer","keys":["ML-DSA-44+Ed25519","P-384"],"phone":"Phone of A. Person","tries":3}
> {"cmd":"confirm","code":"482 913"}
< {"alreadyPresent":0,"event":"paired","fingerprints":["SHA256:...","SHA256:..."],"keys":["ML-DSA-44+Ed25519","P-384"],"phone":"Phone of A. Person"}
> {"cmd":"done"}
< {"event":"finished","summary":"Paired a phone calling itself \"Phone of A. Person\": added SHA256:..., SHA256:...."}
```
