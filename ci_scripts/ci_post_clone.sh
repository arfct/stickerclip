#!/bin/sh
# Xcode Cloud builds from a fresh clone, and Stickerclip.xcodeproj is
# generated from project.yml and gitignored. Generate it here so the
# workflow has a project and the shared Stickerclip scheme to build.
# StickerKit is a local package with no remote dependencies, so there is
# no Package.resolved to copy into place.
set -eu
cd "$CI_PRIMARY_REPOSITORY_PATH"

# Pinned to the version used on developer Macs, so CI generates the same project.
XCODEGEN_VERSION=2.46.0
tools="${TMPDIR:-/tmp}"
curl -fsSL "https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip" -o "$tools/xcodegen.zip"
unzip -q -o "$tools/xcodegen.zip" -d "$tools"
"$tools/xcodegen/bin/xcodegen" generate

if [ ! -f Stickerclip.xcodeproj/xcshareddata/xcschemes/Stickerclip.xcscheme ]; then
    echo "error: project.yml generated no shared Stickerclip scheme for Xcode Cloud to build" >&2
    exit 1
fi
