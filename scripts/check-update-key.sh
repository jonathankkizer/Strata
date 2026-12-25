#!/usr/bin/env bash
#
# Reads the private key that signs updates on stdin, and fails unless it's the partner of
# the public one in Info.plist. Copies of Strata already out there would refuse an update
# signed with any other.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
EXPECTED="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' Info.plist)"
ACTUAL="$(swift -e '
import CryptoKit
import Foundation
guard let seed = Data(base64Encoded: (readLine() ?? "").trimmingCharacters(in: .whitespaces)),
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { exit(1) }
print(key.publicKey.rawRepresentation.base64EncodedString())
')" || { echo "That isn't an update signing key." >&2; exit 1; }
if [[ "$ACTUAL" != "$EXPECTED" ]]; then
    echo "The update signing key doesn't match SUPublicEDKey in Info.plist." >&2
    exit 1
fi
