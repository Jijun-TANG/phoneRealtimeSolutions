#!/bin/sh
#  check.sh — type-check every app source on Linux against the stand-in Apple frameworks.
#  Run it on the host:   sh ios/Tools/uicheck/check.sh      (exit code 0 only with no error and no warning)
#
#    UICHECK_IMAGE    Docker image, default swift:6.2 (nearest to Xcode 26); swift:latest for the newer compiler
#    UICHECK_VOLUME   Docker volume that keeps the build between runs, default askrelay-uicheck
#    UICHECK_SKIP     files to leave out: paths relative to ios/AskRelay, shell patterns allowed
#                     (UICHECK_SKIP="AskRelayApp.swift Relay/*")
#    UICHECK_ONLY     check only Core/ plus these files (same form as UICHECK_SKIP)
#    UICHECK_SRC      another AskRelay folder to check instead of ios/AskRelay (an old commit, a mutated copy)
#    UICHECK_VERBOSE  1 = print the compiler's whole output (source lines and carets), not only the diagnostics
#
#  A pass means the sources agree with the stand-ins, NOT that Xcode builds the app: read README.md.
set -eu

if [ "${1:-}" != "--inside" ]; then
    here=$(cd "$(dirname "$0")" && pwd)
    src=${UICHECK_SRC:-$here/../../AskRelay}
    src=$(cd "$src" && pwd)
    exec docker run --rm \
        -v "$here":/tool:ro -v "$src":/src:ro -v "${UICHECK_VOLUME:-askrelay-uicheck}":/build \
        -e UICHECK_SKIP="${UICHECK_SKIP:-}" -e UICHECK_ONLY="${UICHECK_ONLY:-}" -e UICHECK_VERBOSE="${UICHECK_VERBOSE:-}" \
        "${UICHECK_IMAGE:-swift:6.2}" sh /tool/check.sh --inside
fi

# ---- inside the container: /tool = this folder (read-only), /src = AskRelay (read-only), /build = the volume ----

# Tells whether a path fits one of the patterns. A `*` also crosses folders.
# Arguments:
#   $1 (path): a source file, relative to ios/AskRelay.
#   $2… (shell patterns): any number of them.
# Returns:
#   0 when one fits, else 1.
matches() {
    path=$1; shift
    for pattern in "$@"; do
        # shellcheck disable=SC2254
        case "$path" in $pattern) return 0 ;; esac
    done
    return 1
}

stage=/build/stage; package=/build/pkg
rm -rf "$stage"
mkdir -p "$stage/App/AskRelay" "$stage/App/Cookbook" "$package"
cp /tool/Package.swift "$stage/Package.swift"
cp -R /tool/StandIns "$stage/StandIns"
cp /tool/Cookbook/*.swift "$stage/App/Cookbook/"

count=0
set -f  # the patterns in UICHECK_SKIP / UICHECK_ONLY are matched by `case`, not expanded against the disk
for file in $(cd /src && find . -name '*.swift' | sed 's|^\./||' | sort); do
    if [ -n "$UICHECK_ONLY" ]; then
        # shellcheck disable=SC2086
        matches "$file" 'Core/*' $UICHECK_ONLY || continue
    fi
    # shellcheck disable=SC2086
    if [ -n "$UICHECK_SKIP" ] && matches "$file" $UICHECK_SKIP; then continue; fi
    mkdir -p "$stage/App/AskRelay/$(dirname "$file")"
    cp "/src/$file" "$stage/App/AskRelay/$file"
    count=$((count + 1))
done
set +f

# The substitutions: the only places where the checked text differs from the repository (README.md lists them).
find "$stage/App" -name '*.swift' -exec sed -i \
    -e 's/^import Foundation$/import AppleFoundation/' \
    -e 's/^import CoreImage\.CIFilterBuiltins$/import CIFilterBuiltins/' {} +

# Copy into the package only what changed, so that an unchanged tree is not compiled again.
(cd "$stage" && find . -type f) | while read -r file; do
    if ! cmp -s "$stage/$file" "$package/$file"; then
        mkdir -p "$package/$(dirname "$file")"
        cp "$stage/$file" "$package/$file"
    fi
done
(cd "$package" && find . -type f) | while read -r file; do
    [ -e "$stage/$file" ] || rm -f "$package/$file"
done
find "$package" -type d -empty -delete

# The app module is compiled again on every run (a few seconds; the stand-ins stay cached), so that
# every warning is printed every time: the build cache would otherwise show a warning only once.
# Two build layouts: swift:6.2 (…/debug/AskRelay.build) and the newer build system (…/AskRelay-t.build).
rm -rf /build/scratch/*/debug/AskRelay.build /build/scratch/*/debug/Modules/AskRelay.swiftmodule \
    /build/scratch/out/Intermediates.noindex/*/*/AskRelay*.build /build/scratch/out/Products/*/AskRelay.*

log=/build/last.log
status=0
swift build --package-path "$package" --scratch-path /build/scratch -Xswiftc -diagnostic-style=llvm > "$log" 2>&1 || status=$?
sed -i "s/$(printf '\033')\[[0-9;]*m//g" "$log"  # newer toolchains colour the diagnostics even into a file

paths='s|/build/pkg/App/AskRelay/|ios/AskRelay/|g; s|/build/pkg/App/Cookbook/|ios/Tools/uicheck/Cookbook/|g; s|/build/pkg/StandIns/|ios/Tools/uicheck/StandIns/|g'
if [ -n "$UICHECK_VERBOSE" ]; then
    sed "$paths" "$log"
else
    # One line per diagnostic, each once (the compiler repeats them), in the compiler's order.
    grep -E '^[^ ].*: (error|warning|note): ' "$log" | sed "$paths" | awk '!seen[$0]++' || true
fi
errors=$(grep -E '^[^ ].*: error: ' "$log" | sort -u | wc -l)
warnings=$(grep -E '^[^ ].*: warning: ' "$log" | sort -u | wc -l)
compiler=$(swift --version 2>/dev/null | head -1 | sed 's/ (.*//')
if [ "$status" -eq 0 ] && [ "$warnings" -eq 0 ]; then
    echo "uicheck: OK — $count app files and the cookbook type-check against the stand-ins ($compiler)"
    exit 0
fi
# A failure that is not a diagnostic (the package itself, the linker): show the end of the log.
if [ "$errors" -eq 0 ] && [ "$warnings" -eq 0 ]; then sed "$paths" "$log" | tail -30; fi
echo "uicheck: FAILED — $errors error(s), $warnings warning(s) in $count app files ($compiler; UICHECK_VERBOSE=1 shows the source lines)"
exit 1
