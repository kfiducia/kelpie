#!/bin/bash
# Tests for publish-public.sh's checks (--check-dir), on small fixture folders.
#   scripts/test-publish-public.sh
# The fake UDIDs, token and hostname are put together at run time, so this file itself passes
# the checks it tests.
set -uo pipefail
SCRIPT=$(cd "$(dirname "$0")" && pwd)/publish-public.sh
ROOT=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/kelpie-publish-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
host="secret""-host-name"
pass=0 fail=0

denylist() { printf '%b' "$1" >"$tmp/denylist"; }

# A clean tree: one source file and the repo's gitleaks settings.
tree() {
  rm -rf "$tmp/t"
  mkdir -p "$tmp/t/App"
  echo 'let greeting = "hello"' >"$tmp/t/App/main.swift"
  cp "$ROOT/.gitleaks.toml" "$tmp/t/"
}

# expect <pass|fail> <name> [dir]: runs the checks on $tmp/t (or dir).
expect() {
  local want=$1 name=$2 dir=${3:-$tmp/t} got rc=0
  KELPIE_PUBLIC_DENYLIST=$tmp/denylist "$SCRIPT" --check-dir "$dir" >"$tmp/out" 2>&1 || rc=$?
  if [[ $rc == 0 ]]; then got=pass; else got=fail; fi
  if [[ $got == "$want" ]]; then pass=$((pass + 1)); echo "ok   $name"
  else fail=$((fail + 1)); echo "FAIL $name (wanted $want, got $got)"; sed 's/^/     /' "$tmp/out"; fi
  if grep -qF "$host" "$tmp/out"; then fail=$((fail + 1)); echo "FAIL $name printed a denylisted string"; fi
}

denylist "# private names\n$host\n"
tree; expect pass "clean tree"
tree; echo "ssh $host.example" >"$tmp/t/App/notes.txt"; expect fail "denylisted string in a text file"
tree; echo "ssh $host" | tr '[:lower:]' '[:upper:]' >"$tmp/t/App/notes.txt"; expect fail "denylisted string, other case"
tree; printf 'png\0\0%s\0' "$host" >"$tmp/t/App/shot.png"; expect fail "denylisted string in a binary file"
tree; touch "$tmp/t/App/$host-capture.json"; expect fail "denylisted string in a file name"
tree; ln -s /etc/hosts "$tmp/t/App/link"; expect fail "symlink"
tree; mkdir -p "$tmp/t/docs/threat-models"; touch "$tmp/t/docs/threat-models/x.md"; expect fail "threat models present"
tree; mkdir -p "$tmp/t/relay"; touch "$tmp/t/relay/RUNBOOK.md"; expect fail "relay runbook present"
tree; mkdir -p "$tmp/t/docs/notes"; touch "$tmp/t/docs/notes/x.md"; expect fail "investigation notes present"
tree; echo "device 00008110""-0123456789abcdef" >"$tmp/t/App/d.txt"; expect fail "lowercase 8-16 UDID"
tree; echo "device 00008110""-0123456789ABCDEF" >"$tmp/t/App/d.txt"; expect fail "uppercase 8-16 UDID"
tree; echo "UDID: 0a1b2c3d4e5f6a7b8c9d""0a1b2c3d4e5f6a7b8c9d" >"$tmp/t/App/d.txt"; expect fail "40-hex UDID after UDID:"
token="ghp_""4f9Qx2LmN8vR1tY6uZ3wK7pB0sD5hJ9cE2aG"
tree; echo "let t = \"$token\"" >"$tmp/t/App/k.swift"; expect fail "GitHub token (gitleaks)"
# Places gitleaks' own config skips by name: the scan must still see them.
tree; echo "<svg><!-- $token --></svg>" >"$tmp/t/App/icon.svg"; expect fail "token in an .svg"
tree; mkdir -p "$tmp/t/node_modules/x"; echo "t = '$token'" >"$tmp/t/node_modules/x/k.js"; expect fail "token under node_modules"
tree; echo "{\"t\": \"$token\"}" >"$tmp/t/package-lock.json"; expect fail "token in package-lock.json"
# Archives of any kind are refused, by name or by their first bytes.
tree; echo "hello" >"$tmp/z.txt"; (cd "$tmp" && zip -q t/App/bundle.zip z.txt); expect fail "a .zip, even a clean one"
tree; (cd "$tmp" && zip -q t/App/sheet.xlsx z.txt); expect fail "an .xlsx (a zip)"
tree; (cd "$tmp" && zip -q t/App/data.dat z.txt); expect fail "a zip named .dat (by its bytes)"
tree; gzip -c "$tmp/z.txt" >"$tmp/t/App/blob"; expect fail "gzip data with no extension (by its bytes)"
tree; (cd "$tmp" && tar -cf t/App/blob z.txt); expect fail "a tar with no extension (by its bytes)"
# gitleaks' built-in skips can't match a copy's name, even an unanchored one.
tree; mkdir -p "$tmp/t/notes"; echo "t = '$token'" >"$tmp/t/notes/gitleaks.toml.bak"; expect fail "token in a file named like gitleaks.toml"
# The one exempt file is left out only at its reviewed version.
tree; mkdir -p "$tmp/t/Sources/CLibcrux"; cp "$ROOT/Sources/CLibcrux/libcrux_internal.h" "$tmp/t/Sources/CLibcrux/"
expect pass "the exempt header at its reviewed hash"
echo "// $token" >>"$tmp/t/Sources/CLibcrux/libcrux_internal.h"; expect fail "the exempt header, changed"
# A path-shaped denylist string doesn't show in gitleaks' report (where / becomes __).
denylist "secret-org/infra\n"; tree; mkdir -p "$tmp/t/secret-org/infra"; echo "t = '$token'" >"$tmp/t/secret-org/infra/k.sh"
expect fail "token under a denylisted path"
if grep -qiE 'secret-org(/|__)infra' "$tmp/out"; then fail=$((fail + 1)); echo "FAIL the denylisted path was printed"; fi
denylist "# private names\n$host\n"
tree; echo "let x = 1 // gitleaks"":allow" >"$tmp/t/App/k.swift"; expect fail "inline gitleaks allow comment"
tree; echo "anything" >"$tmp/t/.gitleaksignore"; expect fail ".gitleaksignore in the tree"
tree; rm "$tmp/t/.gitleaks.toml"; expect fail "no .gitleaks.toml"
# The allowlisted test value passes only on the line that sets it.
hmac="dGVzdC1vbmx5LWNoYWxsZW5nZS1rZXktMzItYnl0ZXM="
tree; echo "const HMAC_KEY = \"$hmac\";" >"$tmp/t/App/a.ts"; expect pass "allowlisted test value on its own line"
tree; echo "const HMAC_KEY = \"$hmac\"; const T = \"$token\";" >"$tmp/t/App/a.ts"; expect fail "token on the allowlisted line"
tree; echo "t = '$token'" >"$tmp/z.txt"; (cd "$tmp" && tar -czf t/App/bundle.tgz z.txt); expect fail "compressed tarball refused"
tree; printf '%%PDF-1.4\n1 0 obj << /T (%s) >> endobj\n%%%%EOF\n' "$token" >"$tmp/t/App/doc.pdf"; expect fail "token in a PDF (binary by content)"
tree; printf 'SQLite format 3\0\0\0%s\0' "$token" >"$tmp/t/App/cache.db"; expect fail "token in a binary file with NULs"
# The relay tests' two throwaway keys pass, exactly as committed; no other key does.
tree; mkdir -p "$tmp/t/relay/test"; cp "$ROOT/relay/test/fixtures.ts" "$tmp/t/relay/test/"; expect pass "the relay test fixtures as committed"
key=$(openssl genpkey -algorithm ed25519 2>/dev/null)
tree; printf 'export const TEST_APNS_P8 = `%s`;\n' "$key" >"$tmp/t/App/fixtures.ts"; expect fail "another key under an allowlisted name"
tree; sed 's/TEST_APNS_P8/REAL_KEY/' "$ROOT/relay/test/fixtures.ts" >"$tmp/t/App/fixtures.ts"; expect fail "the test key under another name"
tree; mkdir -p "$tmp/t/App/x"$'\n'"Sources/CLibcrux"; echo "let t = \"$token\"" >"$tmp/t/App/x"$'\n'"Sources/CLibcrux/libcrux_internal.h"
expect fail "line break in a folder name (could pose as an exempt file)"
tree; long=$(printf 'a%.0s' {1..230}); echo "let t = \"$token\"" >"$tmp/t/App/$long.swift"; expect fail "token in a file with a very long name"
tree; echo "device 00008110""-0123456789abcdef" >"$tmp/t/App/$host-d.txt"; expect fail "UDID in a file with a denylisted name (name not printed)"
tree; echo "let t = \"$token\"" >"$tmp/t/App/$host.swift"; expect fail "token in a file with a denylisted name (name not printed)"
# A folder whose path has characters sed or a regex would choke on.
rm -rf "$tmp/p|q.[x]"; tree; mv "$tmp/t" "$tmp/p|q.[x]"; touch "$tmp/p|q.[x]/App/$host.json"
expect fail "denylisted file name, odd characters in the folder" "$tmp/p|q.[x]"
rm -rf "$tmp/p|q.[x]"

# The denylist itself.
tree; denylist "$host\r\n"; echo "ssh $host" >"$tmp/t/App/notes.txt"; expect fail "CRLF denylist still matches"
tree; denylist "  $host  \n"; echo "ssh $host" >"$tmp/t/App/notes.txt"; expect fail "spaces around a denylist line"
tree; denylist "\xef\xbb\xbf$host\n"; echo "ssh $host" >"$tmp/t/App/notes.txt"; expect fail "denylist starting with a byte-order mark"
tree; denylist "# only a comment\n\n"; expect fail "denylist with no strings refuses to run"
tree; rm -f "$tmp/denylist"; expect fail "missing denylist refuses to run"

# --push only pushes the commit an earlier run recorded, unchanged. These all stop before any
# network call: the clone's origin is never contacted, and stdin is never a terminal.
denylist "$host\n"
pushdir() {
  rm -rf "$tmp/w"; mkdir -p "$tmp/w"; tree; mv "$tmp/t" "$tmp/w/public"
  git -C "$tmp/w/public" init -q
  git -C "$tmp/w/public" remote add origin git@github.com:kfiducia/kelpie.git
  git -C "$tmp/w/public" add -A
  snapcommit
  echo snapshot-2026-01-02-abc1234 >"$tmp/w/branch"
}
snapcommit() {
  git -C "$tmp/w/public" -c commit.gpgsign=false -c user.name=kfiducia -c user.email=2998363+kfiducia@users.noreply.github.com \
    commit -qm "Snapshot of the private development repository at abc1234"
  git -C "$tmp/w/public" rev-parse HEAD >"$tmp/w/commit"
}
expect_push() {
  local name=$1 rc=0
  KELPIE_PUBLIC_DENYLIST=$tmp/denylist "$SCRIPT" --push "$tmp/w" </dev/null >"$tmp/out" 2>&1 || rc=$?
  if [[ $rc != 0 ]] && grep -qF "$2" "$tmp/out"; then pass=$((pass + 1)); echo "ok   $name"
  else fail=$((fail + 1)); echo "FAIL $name"; sed 's/^/     /' "$tmp/out"; fi
}
pushdir; expect_push "--push needs a terminal" "on a terminal"
pushdir; git -C "$tmp/w/public" -c commit.gpgsign=false -c user.name=kfiducia -c user.email=2998363+kfiducia@users.noreply.github.com commit -q --allow-empty -m later
expect_push "--push refuses a moved commit" "has moved"
pushdir; echo x >>"$tmp/w/public/App/main.swift"; expect_push "--push refuses a changed tree" "has changes"
pushdir; git -C "$tmp/w/public" remote set-url origin git@github.com:kfiducia/kelpie-dev.git
expect_push "--push refuses a clone that isn't the public repo" "doesn't push to"
pushdir; echo "ssh $host" >"$tmp/w/public/App/n.txt"; git -C "$tmp/w/public" add -A; snapcommit
expect_push "--push checks again" "not published"
pushdir; echo main >"$tmp/w/branch"; expect_push "--push never pushes to main" "isn't a snapshot branch"
denylist "$host\nprivate@example.invalid\n"; pushdir
git -C "$tmp/w/public" -c commit.gpgsign=false -c user.name=t -c user.email=private@example.invalid \
  commit -q --amend --reset-author --no-edit; git -C "$tmp/w/public" rev-parse HEAD >"$tmp/w/commit"
expect_push "--push refuses any other author" "authored and committed as"
denylist "$host\n"
pushdir; echo snapshot-2026-01-02-def5678 >"$tmp/w/branch"; expect_push "--push: branch must match the commit" "doesn't match"
rm -rf "$tmp/w"

echo "$pass passed, $fail failed"
[[ $fail == 0 ]]
