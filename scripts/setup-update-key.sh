#!/usr/bin/env bash
#
# Copies the key that signs updates from this Mac's Keychain to the repository secret the
# release workflow reads, SPARKLE_PRIVATE_KEY. It goes from one to the other through a
# pipe, never a file or an argument. macOS asks before letting `security` read it, so run
# this where you can see the screen.
#
# Sparkle's generate_keys made the key, as an item of its own under the account "strata".
# Keep a copy somewhere safe as well: GitHub won't give a secret back.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

key() { security find-generic-password -s https://sparkle-project.org -a strata -w; }

key | scripts/check-update-key.sh
key | tr -d '\n' | gh secret set SPARKLE_PRIVATE_KEY
