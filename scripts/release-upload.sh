#!/bin/bash
# Upload a Kelpie build made by release-build.sh, after checking it is the IPA that was built.
#   release-upload.sh <out dir>
set -euo pipefail
OUT=$1
ipa="$OUT/export/Kelpie.ipa"
grep -qx "ipa_sha256=$(shasum -a 256 "$ipa" | awk '{print $1}')" "$OUT/build-info" || { echo "IPA differs from the one built" >&2; exit 1; }
. "$(dirname "$0")/asc-key.sh"
PATH=/usr/bin:/bin:/usr/sbin:/sbin API_PRIVATE_KEYS_DIR="$ASC_DIR" \
  xcrun altool --upload-app -f "$ipa" -t ios --api-key "$KEY_ID" --api-issuer "$ISSUER"
