#!/usr/bin/env bash
#
# Writes the feed that tells Strata there's a new version, and signs it.
#
#   make-appcast.sh VERSION BUILD DMG DMG_URL OUTPUT
#
# SIGN_UPDATE is Sparkle's sign_update tool. The private key is read from
# SPARKLE_PRIVATE_KEY, or from this Mac's Keychain if that isn't set.
#
# There's only ever one item: the feed is an asset of the release it describes, and Strata
# reads whichever release is newest.

set -euo pipefail
VERSION="$1" BUILD="$2" DMG="$3" URL="$4" OUTPUT="$5"
: "${SIGN_UPDATE:?Set SIGN_UPDATE to the path of the sign_update tool}"
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# On stdin, so the key never shows in the process list.
sign() {
    if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
        printf '%s' "$SPARKLE_PRIVATE_KEY" | "$SIGN_UPDATE" --ed-key-file - "$@"
    else
        "$SIGN_UPDATE" --account strata "$@"
    fi
}

NOTES="$("$SCRIPTS/release-notes.sh" "$VERSION")"
# e.g.  sparkle:edSignature="…" length="4334015"
SIGNATURE="$(sign "$DMG")"

cat > "$OUTPUT" <<XML
<?xml version="1.0" encoding="utf-8" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <title>Strata</title>
        <sparkle:bundleIdentifier>com.kizersolutions.strata</sparkle:bundleIdentifier>
        <item>
            <title>Strata $VERSION</title>
            <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
            <sparkle:version>$BUILD</sparkle:version>
            <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
            <description sparkle:format="markdown"><![CDATA[
$NOTES
]]></description>
            <enclosure url="$URL" type="application/x-apple-diskimage" $SIGNATURE />
        </item>
    </channel>
</rss>
XML

xmllint --noout "$OUTPUT"
sign "$OUTPUT"
sign --verify "$OUTPUT"
