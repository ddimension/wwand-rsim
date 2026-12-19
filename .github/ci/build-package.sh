#!/bin/bash
# Build the rsim-card Debian package from this tree: the orig tarball is the
# tree at HEAD without debian/ and .github/ (git archive, so only what is
# committed goes in), debian/ is laid on top, then source + binary packages
# and lintian (informational). Runs inside the image from .github/ci/Dockerfile.
#
#   build-package.sh <repo> <outdir>
set -euo pipefail
REPO=$(realpath "$1"); OUT=$(realpath -m "$2")
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

NAME=$(sed -n '1s/^\([^ ]*\) .*/\1/p' "$REPO/debian/changelog")
VER=$(sed -n '1s/^[^ ]* (\([^)]*\)).*/\1/p' "$REPO/debian/changelog")
UP=${VER%-*}; UP=${UP#*:}

git config --global --add safe.directory "$REPO"
git -C "$REPO" archive --format=tar --prefix="$NAME-$UP/" HEAD -- . ':!debian' ':!.github' \
	| xz -T0 > "$WORK/${NAME}_${UP}.orig.tar.xz"
tar -C "$WORK" -xJf "$WORK/${NAME}_${UP}.orig.tar.xz"
cp -a "$REPO/debian" "$WORK/$NAME-$UP/"

echo "::group::dpkg-buildpackage"
(cd "$WORK/$NAME-$UP" && dpkg-buildpackage -us -uc -sa -j"$(nproc)")
echo "::endgroup::"

mkdir -p "$OUT"
find "$WORK" -maxdepth 1 \( -name '*.deb' -o -name '*.ddeb' -o -name '*.dsc' -o -name '*.tar.*' \
	-o -name '*.changes' -o -name '*.buildinfo' \) -exec cp -L {} "$OUT/" \;

echo "::group::lintian (informational)"
lintian --no-tag-display-limit "$OUT"/*.changes || true
echo "::endgroup::"
ls -la "$OUT"
