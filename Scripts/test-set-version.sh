#!/usr/bin/env bash
# Only exercise an exported copy. No Xcode installation or signing is needed.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/northwake-version.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
project=Northwake.xcodeproj/project.pbxproj
mkdir -p "$work/Scripts" "$work/Northwake.xcodeproj"
cp Scripts/set-version.sh "$work/Scripts/"
cp "$project" "$work/original"
cp VERSION "$work/VERSION"
cd "$work"
cp VERSION before

reject() {
    if [[ -f "$project" ]]; then cp "$project" snapshot; fi
    if Scripts/set-version.sh "$@" >output 2>&1; then
        echo "Expected set-version to reject: $*" >&2
        exit 1
    fi
    cmp before VERSION
    if [[ -f snapshot ]]; then cmp snapshot "$project"; fi
}

reject 7.12.345  # No project.
test ! -e "$project"
cp original "$project"
reject
reject 7.12
reject 7.12.345-rc
reject 7.12.345 extra
sed '/MARKETING_VERSION/d' original > "$project"
reject 7.12.345
sed 's/MARKETING_VERSION = [0-9.]*;/MARKETING_VERSION = invalid;/' original > "$project"
reject 7.12.345
sed 's/PRODUCT_NAME = NorthwakeTunnel;/PRODUCT_NAME = Northwake;/' original > "$project"
reject 7.12.345  # Four versions, but none for the extension.

cp original "$project"
sed -E 's/MARKETING_VERSION = [0-9.]+;/MARKETING_VERSION = 7.12.345;/' original > expected
test "$(grep -Fc 'MARKETING_VERSION = 7.12.345;' expected)" -eq 4
for pass in 1 2; do
    Scripts/set-version.sh 7.12.345
    printf '7.12.345\n' | cmp - VERSION
    cmp expected "$project"  # Build numbers and all unrelated settings unchanged.
done
echo "PASS: invalid input, project validation, all four versions and repeated updates."
