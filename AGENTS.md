# Kelpie — notes for agents

Kelpie is an iOS (SwiftUI) client for Herdr. `README.md` explains what it does and how the parts fit.

## Which repository
- This is **kfiducia/kelpie-dev (private)**, and it is where all work happens: branches, PRs,
  release branches, tags, TestFlight builds.
- **kfiducia/kelpie (public)** is a snapshot made only by `scripts/publish-public.sh`. Never add it
  as a remote here, never push to it, never repoint `origin` at it.
- Read `RELEASING.md` before anything to do with releases or the public repository.

## Working here
- Worktrees: `~/github/kelpie-dev.worktrees/<topic>`, from `origin/main`; PRs into `main`.
- Tests: `swift test` (HerdrKit; the logic lives there, with swift-testing tests in
  `Tests/HerdrKitTests`). The relay: `npm test` in `relay/`.
- The app: `xcodegen generate` (`nix shell nixpkgs#xcodegen`), then `xcodebuild … -skipPackagePluginValidation`;
  `Kelpie.xcodeproj` is generated and never committed. `scripts/device.sh` shows the full lines.
- Keep logic out of views: put it in HerdrKit, where it can be tested.
- Builds that reach testers come only from `scripts/release-build.sh` on a `release/x.y.z` branch
  (see `RELEASING.md`). Don't cut release branches, bump versions, tag or upload unless asked.
- Don't commit anything that must stay private to a file that gets published (everything except
  `docs/threat-models/`, `docs/notes/` and `relay/RUNBOOK.md` reaches the public snapshot): real hostnames, network names, device
  identifiers, terminal captures, names of other projects.
