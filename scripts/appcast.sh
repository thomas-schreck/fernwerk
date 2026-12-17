#!/bin/sh
# Sparkle appcast for one release, attached to the release as appcast.xml;
# the app reads it from releases/latest/download (SUFeedURL).
#
#   scripts/appcast.sh VERSION BUILD ZIP URL OUT
#
# VERSION is CFBundleShortVersionString, BUILD CFBundleVersion (Sparkle
# compares this one), ZIP the app archive, URL where it is downloaded, OUT
# the appcast to write. The update and the appcast are signed with the
# EdDSA key from $SPARKLE_ED_KEY, else from the login keychain.
set -eu
[ $# -eq 5 ] || { echo "usage: $0 VERSION BUILD ZIP URL OUT" >&2; exit 2; }
version=$1 build=$2 zip=$3 url=$4 out=$5
bin=.build/artifacts/sparkle/Sparkle/bin
min=$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' Resources/Info.plist)

sign() {
	if [ -n "${SPARKLE_ED_KEY:-}" ]; then
		printf '%s\n' "$SPARKLE_ED_KEY" | "$bin/sign_update" --ed-key-file - "$@"
	else
		"$bin/sign_update" "$@"
	fi
}

# The key must be the one the app trusts, or every installation would refuse
# the update. Checked for the keychain key only; a key from the environment
# (CI) cannot be compared here.
want=$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' Resources/Info.plist)
if [ -z "${SPARKLE_ED_KEY:-}" ] && [ "$("$bin/generate_keys" -p)" != "$want" ]; then
	echo "appcast.sh: the keychain's Sparkle key is not SUPublicEDKey of Resources/Info.plist" >&2
	exit 1
fi

# sparkle:edSignature="…" length="…"
enclosure=$(sign "$zip")
cat > "$out" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Fernwerk</title>
    <sparkle:bundleIdentifier>de.schreck-thomas.fernwerk</sparkle:bundleIdentifier>
    <item>
      <title>Fernwerk $version</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$min</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>https://github.com/thomas-schreck/fernwerk/releases/tag/v$version</sparkle:fullReleaseNotesLink>
      <enclosure url="$url" type="application/octet-stream" $enclosure />
    </item>
  </channel>
</rss>
XML
# Embeds the feed signature (SURequireSignedFeed).
sign --disable-signing-warning "$out"
sign --verify "$out" >/dev/null || { echo "appcast.sh: the signed feed does not verify" >&2; exit 1; }
