#!/usr/bin/env bash
set -euo pipefail
script_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd "$script_directory/../../.." && pwd)"
cd "$repository_root"

# The older nixpkgs fastlane cannot obtain Apple's current authentication
# service key. Pin the working client and its Ruby ABI, not the system Ruby 2.6.
if ! command -v ruby >/dev/null || ! ruby -e 'exit(RUBY_VERSION.start_with?("3.4.") ? 0 : 1)'; then
  if [[ "${1:-}" == '--ruby-ready' ]]; then
    printf 'Ruby 3.4 is required for the pinned APNs setup tooling.\n' >&2
    exit 1
  fi
  exec nix shell nixpkgs#ruby_3_4 --command bash "$0" --ruby-ready
fi
export MEDINAG_APNS_RUBY="$(ruby -rrbconfig -e 'print RbConfig.ruby')"
export MEDINAG_APNS_TOOL_DIR="$repository_root/apps/ios/.tools/fastlane-2.242.0"
export GEM_HOME="$MEDINAG_APNS_TOOL_DIR"
export GEM_PATH="$MEDINAG_APNS_TOOL_DIR"
if [[ ! -f "$MEDINAG_APNS_TOOL_DIR/bin/fastlane" ]]; then
  "$MEDINAG_APNS_RUBY" -S gem install fastlane --version 2.242.0 \
    --install-dir "$MEDINAG_APNS_TOOL_DIR" --no-document
fi
exec node scripts/run-apns-setup.mjs
