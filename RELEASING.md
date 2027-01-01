# Where Kelpie's code lives, and how it's released

## Two repositories

| Repository | Visibility | What it is |
| --- | --- | --- |
| `kfiducia/kelpie-dev` | private | **Where all work happens.** Every clone's `origin`. Branches, PRs, `release/x.y.z` branches, release tags and TestFlight builds are all here. |
| `kfiducia/kelpie` | public | **A snapshot**, refreshed by `scripts/publish-public.sh`. Each refresh is one new commit made from `git archive` of a commit on kelpie-dev's `main`, opened as a PR there. Nothing else is ever pushed to it. |

Both were renamed on 2026-12-16: kelpie-dev was `herdr-mobile-dev`, and kelpie was `herdr-mobile`.
The local checkout is `~/github/kelpie-dev`, with worktrees in `~/github/kelpie-dev.worktrees/<topic>`.

Why two: everyday work produces things that mustn't be public: real terminal captures, network
and machine names, device identifiers, the full threat model (`docs/threat-models/`),
investigation notes (`docs/notes/`) and the relay's runbook (`relay/RUNBOOK.md`), all kept out by `.gitattributes` `export-ignore`. The public repository gets only a checked snapshot.

**Never:**
- add a remote for `kfiducia/kelpie` to a kelpie-dev clone, or push a kelpie-dev branch or tag to it;
- repoint `origin` at the public repository;
- make kelpie-dev public, or fork it to make the public one.

## Day to day

1. Worktree from `origin/main`, change, `swift test`, PR into `main` on kelpie-dev.
2. Review, then merge into `main`. Merged is not released: users get it with the next TestFlight build.

## A TestFlight release

1. Cut `release/x.y.z` from `main` and push it.
2. Bump the version (`project.yml`: `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`) in a PR
   into `release/x.y.z` (branch `bump-x.y.z`), and merge it.
3. Build from a clean worktree of `release/x.y.z` at its pushed head:
   `scripts/release-build.sh <worktree> <out dir>`. It builds that commit only and refuses anything
   else (wrong branch, local edits, unpushed head, wrong bundle, version or entitlements). The out
   dir must be outside the repo; a previous build's out dir is deleted and reused. It prints
   `build=<n>`: that's the `<build>` below.
4. Tag that exact commit, signed, and push the tag:
   `git tag -s v<x.y.z>+<build> -m "Kelpie <x.y.z> (<build>)"`, then
   `git push origin v<x.y.z>+<build>`.
5. Upload that build: `scripts/release-upload.sh <out dir>` (it checks the IPA is the one built).
6. Merge `release/x.y.z` back into `main` with a merge commit, so the tag stays reachable from `main`.

The App Store Connect key reaches the scripts at run time through `scripts/asc-key.sh`, from the
maintainer's local configuration. It is never in the repository.

## Refreshing the public repository

After a release is merged back into `main` (step 6 above):

```sh
scripts/publish-public.sh v<x.y.z>+<build>   # build, check and commit the snapshot
scripts/publish-public.sh --push <folder>    # push that commit, after you type "publish"
```

- It takes a commit (default `origin/main`) and refuses one not on kelpie-dev's `main`, so only
  reviewed, merged code is published. Publishing a release tag keeps the public code matched to a
  TestFlight build. It also refuses a clone whose `origin` isn't kelpie-dev, or that has any remote
  reaching the public repository (by its current or old name, after git's URL rewriting).
- It clones the public repository into a temporary folder, replaces its tree with the snapshot,
  and checks it. A check that finds something, or that errors, stops it. Its output names files,
  never a denylisted string (a line that would show one is replaced):
  - no `docs/threat-models/`, `docs/notes/` or `relay/RUNBOOK.md`, no symlinks, and no line break in a file or folder name;
  - none of the strings in the maintainer's private denylist (`~/.config/herdr-mobile/public-denylist`,
    outside the repo; it won't run without one, or with one that has no strings), case ignored,
    in the plain bytes of any file (binary files included) or in any file or folder name;
  - no device UDID in either form it knows: `<8 hex>-<16 hex>` standing alone (newer devices),
    or 40 hex within a few characters after the word "UDID" (older ones);
  - no archive or compressed file of any kind (zip, and the formats built on it such as `.xlsx`
    and `.ipa`; tar, gzip, xz, 7z, disk images…), known by its name or its first bytes: what's
    inside one can't be checked like the rest. Unpack it into the tree instead;
  - gitleaks, its default rules, over every file: it scans a flat copy in which each file is a
    `.txt` that starts with a line of text, so its built-in skips (images, PDFs, lockfiles,
    `node_modules`…, and anything that looks like a binary format) don't apply, plus the printable
    text of every binary file. `.gitleaks.toml` allows a few known test values, each only on its
    own lines (the relay tests' throwaway keys only as their whole block, under their own names).
    The script leaves out one file, at the version that was reviewed (`EXEMPT_PATH` and
    `EXEMPT_SHA256`: the vendored ML-DSA header, constant tables throughout); a change to it stops
    the run until it's reviewed again. A change to any of these is a change to this check. No
    inline gitleaks allow comment or `.gitleaksignore` is allowed.
- It commits the snapshot there, authored and committed as exactly the GitHub login and no-reply
  address the public history already uses (whatever git config says; `--push` checks it again),
  and stops. Read the whole diff it writes (`snapshot.diff` in the
  folder it names).
- **Pushing is publishing.** `--push <folder>` pushes the commit you read, and only if it is
  unchanged: it refuses a folder whose commit moved or whose tree changed, or whose branch name
  isn't the snapshot's own, and runs the checks again. It pushes a `snapshot-<date>-<commit>` branch to the public repository and opens a PR
  there. Anyone can read that branch the moment it's pushed, and deleting it later doesn't take it
  back. The PR is only for the record.

The checks catch mistakes; they don't prove a tree is clean. They don't recognise:
- threat-model, runbook or investigation text outside the folders and file above;
- other identifiers, such as CoreDevice UUIDs (they look like the transcript fixtures' ordinary
  UUIDs), or a UDID in another layout;
- a denylisted string that isn't stored as plain bytes: in an image's compressed data (a
  screenshot), or in UTF-16 or base64. Look at every new binary file in the diff;
- an archive in a format whose first bytes it doesn't know, with a name that doesn't say what it is;
- a change to `.gitleaks.toml` that silences a rule: review it as you would the script.

Add a string to the denylist when something new must stay private. `scripts/test-publish-public.sh`
tests the checks.

Refresh it after a TestFlight release, when the public code should catch up; there is no fixed
schedule.
