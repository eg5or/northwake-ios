#!/usr/bin/env bash
# Update the marketing version of the app and its packet tunnel extension.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -ne 1 || ! "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Usage: Scripts/set-version.sh <major.minor.patch>" >&2
    exit 2
fi

project=Northwake.xcodeproj/project.pbxproj
if [[ ! -f "$project" || -L "$project" || -L Northwake.xcodeproj || ! -f VERSION || -L VERSION ]]; then
    echo "Expected regular files VERSION and $project." >&2
    exit 1
fi

# Stage both files on the same filesystem. Check each target and configuration
# so a duplicate entry cannot hide a missing version in the other target.
work="$(mktemp -d ./.set-version.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
if ! awk -v version="$1" '
    $1 == "isa" {
        config = ($3 == "XCBuildConfiguration;")
        product = ""
        versions = 0
    }
    config && $1 == "PRODUCT_NAME" { product = $3 }
    /^[[:space:]]*MARKETING_VERSION[[:space:]]*=/ {
        if (!config || ++versions != 1) exit 1
        if ($0 !~ /^[[:space:]]*MARKETING_VERSION[[:space:]]*=[[:space:]]*[0-9]+\.[0-9]+\.[0-9]+;[[:space:]]*$/) exit 1
        sub(/[0-9]+\.[0-9]+\.[0-9]+;/, version ";")
        total++
    }
    config && $1 == "name" && versions { seen[product, $3]++ }
    { print }
    END {
        if (total != 4 || seen["Northwake;", "Debug;"] != 1 || seen["Northwake;", "Release;"] != 1 ||
            seen["NorthwakeTunnel;", "Debug;"] != 1 || seen["NorthwakeTunnel;", "Release;"] != 1) exit 1
    }
' "$project" > "$work/project"; then
    echo "Expected one MARKETING_VERSION in Debug and Release for both Northwake and NorthwakeTunnel." >&2
    exit 1
fi
printf '%s\n' "$1" > "$work/VERSION"
cp -p "$project" "$work/original"
mv "$work/project" "$project"
if ! mv "$work/VERSION" VERSION; then
    mv "$work/original" "$project"
    exit 1
fi

echo "Updated VERSION and all four MARKETING_VERSION entries to $1."
echo "Manually check CURRENT_PROJECT_VERSION in both Northwake and NorthwakeTunnel."
echo "A tag alone does not publish a release."
