#!/bin/bash
# Publish a snapshot of this private repo (kfiducia/kelpie-dev) to the public kfiducia/kelpie.
# The snapshot is `git archive` of one commit on main (export-ignore applies), committed on top
# of the public repo's own history in a temporary clone: nothing of this repo's history goes.
#   publish-public.sh [<commit on origin/main>]   build and check it, write the diff to read
#   publish-public.sh --push <folder>             push exactly that checked snapshot, after you
#                                                 type "publish"
#   publish-public.sh --check-dir <dir>           only run the checks on a folder (tests)
# Pushing is publishing: a branch on a public repository can be read the moment it's pushed,
# and deleting it later doesn't take it back. The checks below are what stand in the way of a
# mistake, so each one fails closed; they catch mistakes, they don't prove a tree is clean.
set -euo pipefail
PUBLIC=kfiducia/kelpie
# The snapshot commit's author and committer: the GitHub login and no-reply address the public
# history already uses.
PUBLIC_NAME=kfiducia
PUBLIC_EMAIL=2998363+kfiducia@users.noreply.github.com
DENYLIST=${KELPIE_PUBLIC_DENYLIST:-$HOME/.config/herdr-mobile/public-denylist}
# gitleaks pinned to one nixpkgs revision, so the rules don't change under us.
GITLEAKS=github:NixOS/nixpkgs/f13cc2263db2091fb4650f8029eb334455cbde33#gitleaks

# The one file the secret scan leaves out, reviewed by hand instead: the vendored ML-DSA-44
# header (OpenSSH), whose constant tables read as keys throughout. Only the reviewed version is
# left out: any change to it stops the run until it is reviewed again and this hash updated.
EXEMPT_PATH=Sources/CLibcrux/libcrux_internal.h
EXEMPT_SHA256=4e5d912e00ac0f585f29d7735fc547d0b7d2ceb134129c1074d3bc4892f79290
# Archives and compressed files of any kind are refused: what's inside one can't be checked
# like the rest (gitleaks would skip its inner files by name and type, and the denylist can't
# read compressed bytes). Known by name, and by their first bytes (magic numbers), so a zip
# called .xlsx, .ipa or .dat is one too.
ARCHIVE_NAME='\.(zip|jar|war|ear|apk|aab|aar|ipa|xpi|crx|whl|egg|nupkg|epub|docx|xlsx|pptx|odt|ods|odp|tar|gz|tgz|tbz2?|txz|xz|bz2|zst|lz4?|lzo|lzma|z|zz|7z|rar|cab|dmg|iso|img|cpio|xar|pkg|sit|arj|ace|deb|rpm)$'
#                zip          gzip compress  xz            bzip2  7z            rar           zstd     cab      xar
ARCHIVE_MAGIC='^(504b0304|504b0506|504b0708|1f8b|1f9d|1fa0|fd377a585a00|425a68|377abcaf271c|526172211a07|28b52ffd|4d534346|78617221)'

die() { echo "$*" >&2; exit 1; }

# Scratch space (the denylist's strings, the scan's copy), removed however the run ends.
scratch=$(mktemp -d "${TMPDIR:-/tmp}/kelpie-check.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
PATTERNS=$scratch/patterns
# The same strings with each / as __, as they appear in the scan copy's file names.
FLAT_PATTERNS=$scratch/flat-patterns

# The denylist's strings, one per line: a leading byte-order mark, comments, blank lines, CRs
# and surrounding spaces dropped. Fails when none are left, so an emptied denylist never means
# "nothing to find".
load_patterns() {
  [[ -r $DENYLIST ]] || die "no private denylist at $DENYLIST (one string per line that must never be published)"
  tr -d '\r' <"$DENYLIST" | LC_ALL=C sed -e $'1s/^\xef\xbb\xbf//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    | grep -vE '^(#|$)' >"$PATTERNS" || true
  [[ -s $PATTERNS ]] || die "the denylist $DENYLIST has no strings in it"
  LC_ALL=C sed -e 's|/|__|g' -e 's|[^A-Za-z0-9_-]|_|g' "$PATTERNS" | cat - "$PATTERNS" >"$FLAT_PATTERNS"
  echo "denylist: $DENYLIST ($(wc -l <"$PATTERNS" | tr -d ' ') strings)" >&2
}

# grep's answer as found (0) / not found (1); anything else is an error, which stops the run.
found() {
  local rc=0
  "$@" || rc=$?
  case $rc in 0) return 0 ;; 1) return 1 ;; *) die "check failed to run (exit $rc): $1 ${*:2:3}…" ;; esac
}

# Prints the file at $1 to stderr, with every line that holds a denylisted string (a file name,
# a line gitleaks quotes, a scan-copy name with / as __) replaced, so the output never shows one.
show() {
  local line
  while IFS= read -r line; do
    if found grep -qiF -f "$FLAT_PATTERNS" <<<"$line"; then
      echo "  (a line naming something on the denylist; see it with grep -iFf $DENYLIST)" >&2
    else
      printf '%s\n' "$line" >&2
    fi
  done <"$1"
}

# Lists (to $2) the files of the tree at $1 that are archives or compressed, by name or by
# their first bytes. Non-zero only on an error.
find_archives() {
  local dir=$1 out=$2 rel magic
  : >"$out" || return 1
  (cd "$dir" && find . -path ./.git -prune -o -type f -print0) >"$scratch/archive-list" || return 1
  while IFS= read -r -d '' rel; do
    rel=${rel#./}
    magic=$(LC_ALL=C head -c 6 "$dir/$rel" | od -An -tx1 | tr -d ' \n') || return 1
    if found grep -qiE "$ARCHIVE_NAME" <<<"$rel" || found grep -qE "$ARCHIVE_MAGIC" <<<"$magic" \
        || [[ $(LC_ALL=C dd if="$dir/$rel" bs=1 skip=257 count=5 2>/dev/null) == ustar ]]; then
      printf '%s\n' "$rel" >>"$out" || return 1
    fi
  done <"$scratch/archive-list"
}

# gitleaks on a flat copy of the tree at $1 in which every file is a .txt named after its path
# (`12-relay__package-lock.json.txt`): gitleaks' built-in config skips whole folders and file
# types by name (node_modules, lockfiles, images, PDFs…), and this way nothing matches them.
# It also skips a file whose contents look like a binary format (a PDF, a database): so each
# copy starts with a line of text, and each binary file's printable text (`strings`) goes in
# as well. Line numbers in its report are one more than the file's. (Archives are refused
# before this.) No .gitleaksignore is read. Non-zero on a finding or an error.
scan_secrets() {
  local dir=$1 copy=$scratch/scan rel name sum n=0 rc=0
  rm -rf "$copy" && mkdir -p "$copy/files" "$copy/no-ignore" || return 1
  (cd "$dir" && find . -path ./.git -prune -o -type f -print0) >"$copy/list" || return 1
  while IFS= read -r -d '' rel; do
    rel=${rel#./}
    case $rel in *$'\n'*) return 1 ;; esac
    if [[ $rel == "$EXEMPT_PATH" ]]; then
      sum=$(shasum -a 256 "$dir/$rel" | cut -d' ' -f1) || return 1
      [[ $sum == "$EXEMPT_SHA256" ]] && continue
      echo "$rel changed since it was reviewed: review it, then update EXEMPT_SHA256" >&2
      return 1
    fi
    n=$((n + 1))
    # Letters, digits, _ and - only: gitleaks' built-in skips match on dots and slashes (even an
    # unanchored `gitleaks\.toml`), so no copy's name can match one.
    name=$n-${rel//\//__}
    name=${name//[^A-Za-z0-9_-]/_}
    ((${#name} <= 200)) || name=$n-long-name
    # A line of text first, so no file starts with a format's signature (%PDF…).
    { echo "a file in the snapshot:"; cat "$dir/$rel"; } >"$copy/files/$name.txt" || return 1
    if [[ -s $dir/$rel ]] && ! found grep -qI . "$dir/$rel"; then
      { echo "printable text of a binary file:"; LC_ALL=C strings -a -n 8 "$dir/$rel"; } \
        >"$copy/files/$name.strings.txt" || return 1
    fi
  done <"$copy/list"
  ((n > 0)) || return 1
  nix run "$GITLEAKS" -- dir "$copy/files" --config "$dir/.gitleaks.toml" \
    --gitleaks-ignore-path "$copy/no-ignore" \
    --no-banner --no-color --redact --verbose --exit-code 1 >"$copy/report" 2>&1 || rc=$?
  show "$copy/report"
  rm -rf "$copy"
  return $rc
}

# Every check on the tree at $1. Prints where problems are, never a denylisted string, and
# returns 1 if there are any. It is called as `check_tree … || die`, where bash ignores set -e
# inside it: every step that can fail says so itself (`|| return 1`, or `found`, which exits).
check_tree() {
  local dir=$1 bad=0 paths hits=$scratch/hits
  [[ ! -e $dir/docs/threat-models ]] || { echo "docs/threat-models is in the snapshot" >&2; bad=1; }
  [[ ! -e $dir/docs/notes ]] || { echo "docs/notes is in the snapshot" >&2; bad=1; }
  [[ ! -e $dir/relay/RUNBOOK.md ]] || { echo "relay/RUNBOOK.md is in the snapshot" >&2; bad=1; }

  # Every path, relative to the tree (from inside it, so no character in $dir matters).
  paths=$(cd "$dir" && find . -path ./.git -prune -o -print) || return 1
  [[ -n $paths ]] || return 1
  (cd "$dir" && find . -path ./.git -prune -o -name $'*\n*' -print) >"$hits" || return 1
  [[ ! -s $hits ]] || { echo "a file or folder name has a line break in it" >&2; bad=1; }
  (cd "$dir" && find . -path ./.git -prune -o -type l -print) >"$hits" || return 1
  [[ ! -s $hits ]] || { echo "symlinks are not published:" >&2; show "$hits"; bad=1; }

  # File contents, binary files read as text too (-a), case-insensitive.
  if found grep -rlaiF -f "$PATTERNS" --exclude-dir=.git "$dir" >"$hits"; then
    show "$hits"; echo "^ these files contain denylisted strings" >&2; bad=1
  fi
  # File and folder names. Only counted: the names themselves would show the strings.
  if found grep -qiF -f "$PATTERNS" <<<"$paths"; then
    echo "$(grep -ciF -f "$PATTERNS" <<<"$paths") file or folder names contain denylisted strings;" \
      "list them with: find $dir | grep -iFf $DENYLIST" >&2
    bad=1
  fi
  # Device UDIDs: 8-16 hex (newer devices), and 40 hex next to the word UDID (older ones).
  if found grep -rlaiE --exclude-dir=.git \
      '(^|[^0-9a-z])[0-9a-f]{8}-[0-9a-f]{16}([^0-9a-z]|$)|udid[^0-9a-z]{1,6}[0-9a-f]{40}' "$dir" >"$hits"; then
    show "$hits"; echo "^ these files have something that looks like a device UDID" >&2; bad=1
  fi
  # An inline allow comment, or a .gitleaksignore, would silence the secret scan. (The
  # comment is split so this file doesn't match itself.)
  if found grep -rlaiF --exclude-dir=.git 'gitleaks'':allow' "$dir" >"$hits"; then
    show "$hits"; echo "^ these files turn gitleaks off inline" >&2; bad=1
  fi
  if found grep -qiE '(^|/)\.gitleaksignore$' <<<"$paths"; then
    echo "a .gitleaksignore is in the snapshot" >&2; bad=1
  fi
  find_archives "$dir" "$hits" || return 1
  if [[ -s $hits ]]; then
    show "$hits"; echo "^ archives and compressed files are not published (their insides can't be checked)" >&2; bad=1
  fi
  # Secrets. .gitleaks.toml allows only a few known test values; a change to it is a change to
  # this check. EXEMPT_PATH is the one file left out, at its reviewed hash.
  if [[ ! -f $dir/.gitleaks.toml ]]; then
    echo "no .gitleaks.toml in the snapshot" >&2; bad=1
  elif ! scan_secrets "$dir"; then
    echo "gitleaks found something, or didn't run" >&2; bad=1
  fi
  return $bad
}

# True when commit $2 in the repo $1 is authored and committed as exactly PUBLIC_NAME and
# PUBLIC_EMAIL, the identity the public history already uses.
public_identity() {
  local want=$PUBLIC_NAME$'\n'$PUBLIC_EMAIL$'\n'$PUBLIC_NAME$'\n'$PUBLIC_EMAIL got
  got=$(git -C "$1" log -1 --format='%an%n%ae%n%cn%n%ce' "$2") || return 1
  [[ $got == "$want" ]] || { echo "the snapshot commit isn't authored and committed as $PUBLIC_NAME <$PUBLIC_EMAIL>" >&2; return 1; }
}

# True when a line of $1 is a URL of the kfiducia repository named by the regex $2.
url_is() { found grep -qiE "[:/]kfiducia/$2(\.git)?/?\$" <<<"$1"; }

load_patterns

if [[ ${1:-} == --check-dir ]]; then
  [[ -d ${2:-} ]] || die "usage: $0 --check-dir <dir>"
  check_tree "${2%/}"
  exit
fi

if [[ ${1:-} == --push ]]; then
  # Push the snapshot an earlier run built, checked and committed: the commit that run
  # recorded, unchanged, on a clean tree, from a clone of the public repository.
  work=${2:-}
  work=${work%/}
  [[ -n $work && -d $work && -f $work/commit && -f $work/branch ]] \
    || die "usage: $0 --push <folder an earlier run printed>"
  public=$work/public
  url_is "$(git -C "$public" remote get-url --push origin)" kelpie || die "$public doesn't push to $PUBLIC"
  commit=$(<"$work/commit") branch=$(<"$work/branch")
  # Only ever a new snapshot-<date>-<dev commit> branch, named after the commit's own message:
  # never main, never another name.
  [[ $branch =~ ^snapshot-[0-9]{4}-[0-9]{2}-[0-9]{2}-([0-9a-f]{7,40})$ ]] \
    || die "$work/branch isn't a snapshot branch name"
  short=${BASH_REMATCH[1]}
  [[ $(git -C "$public" log -1 --format=%s "$commit" 2>/dev/null) == "Snapshot of the private development repository at $short" ]] \
    || die "$work/branch doesn't match the snapshot commit"
  public_identity "$public" "$commit" || die "not published"
  [[ $(git -C "$public" rev-parse HEAD) == "$commit" ]] || die "$public has moved since it was checked"
  [[ -z $(git -C "$public" status --porcelain --untracked-files=all) ]] \
    || die "$public has changes since it was checked"
  check_tree "$public" || die "not published"
  [[ -t 0 ]] || die "--push asks for confirmation on a terminal"
  git -C "$public" --no-pager show --shortstat --format='%h %s' "$commit"
  echo "Pushing makes this public at once, on $PUBLIC branch $branch; it can't be taken back."
  read -r -p 'Type "publish" to push it: ' answer
  [[ $answer == publish ]] || die "not pushed"
  git -C "$public" push -q origin "$commit:refs/heads/$branch"
  gh pr create -R "$PUBLIC" --head "$branch" --base main \
    --title "Snapshot of kelpie-dev at $short" \
    --body "A snapshot of the private development repository at \`$short\`, made and checked by \`scripts/publish-public.sh\`."
  rm -rf "$work"
  exit 0
fi

ref=origin/main
for arg in "$@"; do
  case $arg in
    -*) die "unknown option $arg" ;;
    *) ref=$arg ;;
  esac
done

DEV=$(git -C "$(dirname "$0")/.." rev-parse --show-toplevel)

# This clone must be the private repo, and must have no way to reach the public one (by its
# name now, or by its old name, which GitHub redirects to it). The URLs are the ones git uses,
# after any url.*.insteadOf / pushInsteadOf rewriting.
urls=""
for remote in $(git -C "$DEV" remote); do
  urls+=$(git -C "$DEV" remote get-url --all "$remote")$'\n'
  urls+=$(git -C "$DEV" remote get-url --push --all "$remote")$'\n'
done
if url_is "$urls" '(kelpie|herdr-mobile)'; then
  die "this clone has a remote that reaches the public repository: remove it first"
fi
url_is "$(git -C "$DEV" remote get-url origin)" '(kelpie-dev|herdr-mobile-dev)' \
  || die "origin is not kfiducia/kelpie-dev"

git -C "$DEV" fetch -q origin main
commit=$(git -C "$DEV" rev-parse --verify "$ref^{commit}")
git -C "$DEV" merge-base --is-ancestor "$commit" origin/main \
  || die "$ref is not on origin/main: only reviewed, merged code is published"
short=$(git -C "$DEV" rev-parse --short "$commit")

work=$(mktemp -d "${TMPDIR:-/tmp}/kelpie-public.XXXXXX")
gh repo clone "$PUBLIC" "$work/public" -- --quiet
branch=snapshot-$(date +%Y-%m-%d)-$short
git -C "$work/public" switch -q -c "$branch"
# Replace the whole tree with the snapshot, so files deleted in dev disappear here too.
git -C "$work/public" rm -rq --ignore-unmatch .
git -C "$DEV" archive "$commit" | tar -x -C "$work/public"

check_tree "$work/public" || die "not published; the snapshot is in $work/public"

# -f: a file the dev repo tracks must be published even where a .gitignore in the snapshot
# covers its path (the checks above already looked at it).
git -C "$work/public" add -A -f
if git -C "$work/public" diff --cached --quiet; then
  rm -rf "$work"
  echo "the public repository already matches $short: nothing to publish"; exit 0
fi
# The commit's author and committer are public too. The environment overrides any git config.
GIT_AUTHOR_NAME=$PUBLIC_NAME GIT_AUTHOR_EMAIL=$PUBLIC_EMAIL \
  GIT_COMMITTER_NAME=$PUBLIC_NAME GIT_COMMITTER_EMAIL=$PUBLIC_EMAIL \
  git -C "$work/public" commit -q -S -m "Snapshot of the private development repository at $short"
public_identity "$work/public" HEAD || die "not published (folder: $work)"
git -C "$work/public" rev-parse HEAD >"$work/commit"
echo "$branch" >"$work/branch"
git -C "$work/public" show HEAD >"$work/snapshot.diff"
git -C "$work/public" --no-pager show --stat --format='%h %s' HEAD
echo
echo "Checked and committed, not pushed. Read the whole diff: $work/snapshot.diff"
echo "Then, to publish exactly this commit: $0 --push $work"
