# Kelpie privacy policy

Last updated: 2026-12-19

Kelpie is an iPhone and iPad app for the coding agents you run in Herdr on your own computers.
It is made by one person, Kyle Fiducia, and has no accounts, no ads, no analytics and no
tracking.

## What stays on your phone and your computers

- **Your machines and your agents.** Kelpie connects straight to your own computers over SSH.
  What your agents say, your terminals and your answers travel only between your phone and your
  machines. They never pass through a server of ours.
- **Your login key** is made on your phone and never leaves it. It is stored only encrypted, by
  a key inside the phone's Secure Enclave that needs Face ID, and is decrypted in the app's
  memory only while signing in.
- **Machine names and addresses** you add are stored on your phone only.
- **The camera.** Kelpie uses the camera only to read the pairing code a machine shows when you
  add it. Images never leave the phone, and nothing is recorded or kept. The pairing code itself
  is used once, to add that machine, and is not stored.
- **A small troubleshooting file** records when Approve was refused: the shape of the prompt on
  screen, with its letters and digits masked. It stays on your phone, is left out of backups and
  is cleared when you remove a machine or make a new key.

## Notifications

To notify you when nobody is at your computer, Kelpie uses a small push relay we run on
Cloudflare Workers (`kelpie-push`). The relay forwards notifications to Apple's push service and
nothing else.

- **What the relay stores:** your phone's Apple push token and Live Activity token, the name of
  your phone, a hash of the token your computers use to reach it, and the App Attest key that
  proves the request came from the real app. A phone that hasn't checked in for 60 days is
  deleted, so deleting the app removes it within 60 days. To have it removed sooner, ask (see
  Contact).
- **What it can't read:** the text of a notification. Your computer encrypts it to a key that
  exists only in your phone's Secure Enclave (ML-KEM-1024). The relay and Apple see the fixed
  text "Kelpie: An agent needs you"; the kind of notification (a permission request, a
  question or a note), which picks its buttons; a grouping label made of the machine's name
  and the terminal's number (for example `studio.t7`), which keeps one agent's notifications
  together; and the counts shown in a Live Activity (agents needing you, working, done).
- **Machine codes:** so that a computer reported by two others is counted once, the counts come
  to the relay labelled with a scrambled code (a one-way hash) for each computer, never its name.
  The relay keeps them for about 10 minutes and doesn't send them on to Apple.
- **Logs:** the relay keeps short logs of its own outcomes (for example "sent" or "rate
  limited", and the counts a summed Live Activity was sent), with no tokens, message
  contents, device names or IP addresses. Your IP address
  is kept only in a short-lived rate-limit counter that deletes itself when idle.

## Apple

Apple processes push notifications and, if you use TestFlight, the crash reports and feedback
you choose to send. Their privacy policy covers that: <https://www.apple.com/legal/privacy/>.

## Sharing

We don't sell or share data with anyone. There is no third-party code that collects data in the
app.

## Children

Kelpie is a developer tool and isn't meant for children.

## Contact

Questions or requests: open an issue at <https://github.com/kfiducia/kelpie/issues>.

## Changes

If this policy changes, the new version is published here, with its date.
