#!/usr/bin/env bash
# Bump the version, check the build, commit "Release <version>" and tag v<version>. Pushes only with --push.
#
#   scripts/release.sh <version> [--push]
#
# Exit 2 for a bad or non-increasing version, a dirty tree or a branch other than main; exit 1 when the strict build
# fails (the version bump is undone).
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$ROOT" || exit 2
PLUGIN=plugins/bigbooks/.claude-plugin/plugin.json

VERSION=""
PUSH=0
for arg in "$@"; do
    case "$arg" in
    --push) PUSH=1 ;;
    -*) echo "usage: scripts/release.sh <version> [--push]" >&2; exit 2 ;;
    *) [ -z "$VERSION" ] || { echo "usage: scripts/release.sh <version> [--push]" >&2; exit 2; }; VERSION=$arg ;;
    esac
done
[ -n "$VERSION" ] || { echo "usage: scripts/release.sh <version> [--push]" >&2; exit 2; }
printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || { echo "release.sh: version must be MAJOR.MINOR.PATCH" >&2; exit 2; }

CURRENT=$(jq -r .version "$PLUGIN")
IFS=. read -r n1 n2 n3 <<EOT
$VERSION
EOT
IFS=. read -r c1 c2 c3 <<EOT
$CURRENT
EOT
if ! { [ "$n1" -gt "$c1" ] || { [ "$n1" -eq "$c1" ] && { [ "$n2" -gt "$c2" ] || { [ "$n2" -eq "$c2" ] && [ "$n3" -gt "$c3" ]; }; }; }; }; then
    echo "release.sh: $VERSION is not greater than the current version $CURRENT" >&2
    exit 2
fi
[ -z "$(git status --porcelain)" ] || { echo "release.sh: the working tree is not clean" >&2; exit 2; }
[ "$(git rev-parse --abbrev-ref HEAD)" = "main" ] || { echo "release.sh: the branch must be main" >&2; exit 2; }

sed -E "s/^([[:space:]]*\"version\":[[:space:]]*\")[^\"]*(\")/\1$VERSION\2/" "$PLUGIN" >"$PLUGIN.tmp" && mv "$PLUGIN.tmp" "$PLUGIN"
if ! "$ROOT/scripts/build.sh"; then
    git checkout -q -- "$PLUGIN"
    echo "release.sh: the build failed; version left at $CURRENT" >&2
    exit 1
fi
git add "$PLUGIN" &&
    git commit -q -m "Release $VERSION" &&
    git tag -a "v$VERSION" -m "Release $VERSION" || exit 1

if [ "$PUSH" = 1 ]; then
    git push origin main "v$VERSION" || exit 1
else
    echo "Not pushed. Run: git push origin main v$VERSION"
fi
