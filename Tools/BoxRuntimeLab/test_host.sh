#!/usr/bin/env bash
set -euo pipefail
lab="$(cd "$(dirname "$0")" && pwd)"
fixtures="$lab/../BoxGuestFixtures"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [[ "$(uname -s)" == Darwin ]]; then
    suffix=dylib
    library_flags=(-dynamiclib)
    dl_flags=()
else
    suffix=so
    library_flags=(-shared -fPIC)
    dl_flags=(-ldl)
fi
cc -Wall -Wextra -Werror "${library_flags[@]}" "$fixtures/ExternalTweak.c" -o "$work/tweak.$suffix"
cc -Wall -Wextra -Werror -I "$fixtures" "$fixtures/RuntimeProbe.c" "$lab/host_fixture_test.c" "${dl_flags[@]}" -o "$work/probe"
for round in 1 2 3; do
    echo "Host-only fixture round $round"
    "$work/probe" "$work/tweak.$suffix"
done
