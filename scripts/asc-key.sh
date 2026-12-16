# Sourced by device.sh, release-build.sh and release-upload.sh. Reads the App Store Connect API
# key into a private temporary folder, $ASC_DIR, which is removed when the script exits, and sets
# KEY_ID, ISSUER and KEY_FILE.
#
# The key comes from `asc_secret FIELD`, a shell function you define in
# ${XDG_CONFIG_HOME:-~/.config}/herdr-mobile/env (or the file $HERDR_MOBILE_ENV names). FIELD is
# key-id, issuer-id or private-key, and the function prints that value. For example, with the
# values in the macOS Keychain:
#   asc_secret() { security find-generic-password -s "herdr-asc-$1" -w; }
ASC_ENV=${HERDR_MOBILE_ENV:-${XDG_CONFIG_HOME:-$HOME/.config}/herdr-mobile/env}
if [[ -f $ASC_ENV ]]; then
  # shellcheck source=/dev/null
  . "$ASC_ENV"
fi
declare -F asc_secret >/dev/null || {
  echo "define asc_secret FIELD in $ASC_ENV to read the App Store Connect API key (see scripts/asc-key.sh)" >&2
  exit 2
}
ASC_DIR=$(mktemp -d "${TMPDIR:-/tmp}/herdr-asc.XXXXXX")
chmod 700 "$ASC_DIR"
trap 'rm -rf "$ASC_DIR"' EXIT
KEY_ID=$(asc_secret key-id | tr -d '[:space:]')
ISSUER=$(asc_secret issuer-id | tr -d '[:space:]')
[[ $KEY_ID =~ ^[A-Z0-9]+$ && -n $ISSUER ]] || { echo "asc_secret gave no App Store Connect key id or issuer" >&2; exit 1; }
KEY_FILE="$ASC_DIR/AuthKey_$KEY_ID.p8"
(umask 077; asc_secret private-key >"$KEY_FILE")
grep -q 'BEGIN PRIVATE KEY' "$KEY_FILE" || { echo "asc_secret private-key did not print a .p8 key" >&2; exit 1; }
