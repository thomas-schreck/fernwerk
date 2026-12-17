#!/bin/sh
# XPC identity tests (plan 12): copies of fernwerk-xpc-probe signed with
# different identifiers against the installed, running fernwerkd.
#   scripts/xpc-tests.sh "Developer ID Application: …"
set -eu
SIGN_ID=$1
swift build -c release --product fernwerk-xpc-probe >/dev/null
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
fail=0
probe() { # identifier service expected
	exe="$dir/probe-$1-$2"
	cp .build/release/fernwerk-xpc-probe "$exe"
	if [ "$1" = adhoc ]; then
		codesign --force --sign - -i de.schreck-thomas.fernwerk.cli "$exe" 2>/dev/null
	else
		codesign --force --options runtime --sign "$SIGN_ID" -i "$1" "$exe" 2>/dev/null
	fi
	got=$("$exe" "$2")
	if [ "$got" = "$3" ]; then mark=ok; else mark=FAIL; fail=1; fi
	printf '%-4s %-40s %-8s expected %-8s got %s\n' "$mark" "$1" "$2" "$3" "$got"
}
probe de.schreck-thomas.fernwerk.cli      control accepted
probe de.schreck-thomas.fernwerk          control accepted
probe de.schreck-thomas.fernwerk.cli      files   refused
probe de.schreck-thomas.fernwerk.provider files   accepted
probe de.schreck-thomas.fernwerk.provider control refused
probe de.schreck-thomas.fernwerk.sftp     control refused
probe de.schreck-thomas.fernwerk.sftp     files   refused
probe de.schreck-thomas.other             control refused
probe de.schreck-thomas.other             files   refused
probe adhoc                               control refused
exit $fail
