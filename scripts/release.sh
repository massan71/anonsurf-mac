#!/bin/bash
# Builds, zips and publishes a GitHub release, then updates the Homebrew cask.
#
#   scripts/release.sh
#
# Reads the version from Sources/Engine.swift. Expects the tap repository
# (massan71/homebrew-tap) checked out next to this one, as ../homebrew-tap,
# or at $TAP_DIR.
set -euo pipefail
cd "$(dirname "$0")/.."

REPO=massan71/anonsurf-mac
TAP_DIR=${TAP_DIR:-../homebrew-tap}
CASK="$TAP_DIR/Casks/anonsurf-mac.rb"

VERSION=$(sed -n 's/.*static let version = "\([^"]*\)".*/\1/p' Sources/Engine.swift)
TAG="v$VERSION"
ZIP="build/AnonSurf-$VERSION.zip"

[ -z "$(git status --porcelain)" ] || { echo "commit your changes first" >&2; exit 1; }
gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 && { echo "$TAG already released" >&2; exit 1; }

./build.sh
rm -f "$ZIP"
ditto -c -k --keepParent build/AnonSurf.app "$ZIP"
SHA=$(shasum -a 256 "$ZIP" | awk '{print $1}')

git tag "$TAG"
git push origin "$TAG"
gh release create "$TAG" "$ZIP" -R "$REPO" --title "AnonSurf $VERSION" \
  --notes "Install: \`brew install --cask massan71/tap/anonsurf-mac\`"

if [ -f "$CASK" ]; then
  sed -i '' -e "s/^  version \".*\"/  version \"$VERSION\"/" \
            -e "s/^  sha256 \".*\"/  sha256 \"$SHA\"/" "$CASK"
  git -C "$TAP_DIR" add Casks/anonsurf-mac.rb
  git -C "$TAP_DIR" commit -m "anonsurf-mac $VERSION"
  git -C "$TAP_DIR" push
  echo "Updated $CASK"
else
  echo "Tap not found at $TAP_DIR; set version \"$VERSION\" and sha256 \"$SHA\" by hand."
fi
