#!/bin/sh
# Notarizes an app bundle, a disk image or a command line binary with
# Apple's notary service and staples the ticket where macOS allows it (app,
# DMG; a bare binary is checked online instead).
#
#   scripts/notarize.sh PATH
#
# Credentials: the notarytool keychain profile in $NOTARY_PROFILE, else the
# App Store Connect API key in $NOTARY_KEY_PATH, $NOTARY_KEY_ID and
# $NOTARY_ISSUER_ID.
set -eu
[ $# -eq 1 ] || { echo "usage: $0 PATH" >&2; exit 2; }
target=$1

if [ -n "${NOTARY_PROFILE:-}" ]; then
	set -- --keychain-profile "$NOTARY_PROFILE"
else
	set -- --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
case $target in
*.dmg) upload=$target ;;
*) upload=$tmp/upload.zip; ditto -c -k --keepParent "$target" "$upload" ;;
esac

# --wait returns once Apple has decided; the log says why on rejection.
out=$(xcrun notarytool submit "$upload" "$@" --wait --output-format json)
id=$(printf '%s' "$out" | plutil -extract id raw -)
status=$(printf '%s' "$out" | plutil -extract status raw -)
if [ "$status" != Accepted ]; then
	echo "notarization of $target: $status" >&2
	xcrun notarytool log "$id" "$@" >&2 || true
	exit 1
fi
case $target in
*.app | *.dmg) xcrun stapler staple "$target" ;;
esac
echo "notarized: $target ($id)"
