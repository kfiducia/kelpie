# Security Policy

## Reporting a vulnerability

Please report it privately through GitHub: this repository's **Security** tab, then **Report a
vulnerability**. Say what you found, how to reproduce it, and which build you ran (TestFlight shows its
version). Please don't open a public issue for a vulnerability.

## Supported versions

The latest TestFlight build and `main`. Older builds don't get fixes.

## Scope

In scope:

- the iOS and iPadOS app (`App/`), its notification service extension (`Notify/`), widgets and Live
  Activity (`Widgets/`, `Shared/`);
- `Sources/HerdrKit`: the SSH transport, host-key checks, the protocol client and push decryption;
- `Sources/kelpie-push`, the reference push sender;
- `relay/`, the `kelpie-push` Cloudflare Worker that hands each phone a send token.

Out of scope: the Mac side of the connection (Herdr and herdr-core; the Mac app this client pairs
with has [its own policy](https://github.com/kfiducia/herdr-app/blob/main/SECURITY.md)), Apple's push
service, Cloudflare, Tailscale and the machines you connect to.

## How it's built to be safe

- **Connections** are SSH with a post-quantum hybrid key exchange, to machines you add yourself. A
  machine's host key is pinned when it's added (from a scan by one of your machines, or on the first
  connection when you add it by hand), and a key that differs from the pin stops the connection.
  Adding it again from a scan replaces the pin; adding it again by hand keeps it.
- **Push notifications** are sealed on the Mac to each phone's own ML-KEM-1024 key, so Apple's push
  service and the relay carry only ciphertext for the alert text. The phone's private keys stay in its
  Keychain.
- **The relay** never sees notification text. It registers a phone only with an App Attest attestation
  from this app, and a send token reaches only that one phone.

Maintainers reviewing changes in the development repository: the full threat model (assets, trust
boundaries, invariants, accepted risks) is `docs/threat-models/herdr-mobile.md`, which isn't published.
