#!/usr/bin/env bash
# Resolve the current LM Studio release from the vendor's "latest" redirects and
# pin the PKGBUILD. The download URL carries a build number (0.4.29-2) that the
# version alone does not spell and that the AUR keeps in its pkgrel, so a plain
# nvchecker bump asks for the new version under the old build and 404s.
set -euo pipefail

PKGBUILD_PATH="${1:-PKGBUILD}"
[[ -f $PKGBUILD_PATH ]] || { echo "Error: PKGBUILD not found at '$PKGBUILD_PATH'" >&2; exit 1; }

resolve() {
  curl -fsSIL -o /dev/null -w '%{url_effective}' "https://lmstudio.ai/download/latest/linux/$1"
}

x64_url="$(resolve x64)"
arm64_url="$(resolve arm64)"

re='^https://installers\.lmstudio\.ai/linux/(x64|arm64)/([0-9]+(\.[0-9]+)+)-([0-9]+)/LM-Studio-\2-\4-(x64|arm64)\.AppImage$'
[[ $x64_url =~ $re ]] || { echo "Error: unexpected x64 download URL: $x64_url" >&2; exit 1; }
ver="${BASH_REMATCH[2]}"
build="${BASH_REMATCH[4]}"

# The recipe builds both URLs from one version and build, so refuse a feed that
# points the architectures at different releases.
[[ $arm64_url == "https://installers.lmstudio.ai/linux/arm64/${ver}-${build}/LM-Studio-${ver}-${build}-arm64.AppImage" ]] || {
  echo "Error: architectures disagree on the release" >&2
  echo "  x64:   $x64_url" >&2
  echo "  arm64: $arm64_url" >&2
  exit 1
}

current_ver="$(sed -nE 's/^pkgver=([^[:space:]#]+).*/\1/p' "$PKGBUILD_PATH" | head -n1)"
current_build="$(sed -nE 's/^_build=([^[:space:]#]+).*/\1/p' "$PKGBUILD_PATH" | head -n1)"
if [[ $ver == "$current_ver" && $build == "$current_build" ]]; then
  echo "$ver-$build (already pinned)"
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsL --retry 3 -o "$tmp/x64" "$x64_url"
curl -fsL --retry 3 -o "$tmp/arm64" "$arm64_url"
x64_sum="$(sha256sum "$tmp/x64" | awk '{print $1}')"
arm64_sum="$(sha256sum "$tmp/arm64" | awk '{print $1}')"

sed -i -E \
  -e "s/^pkgver=.*/pkgver=${ver}/" \
  -e "s/^_build=.*/_build=${build}/" \
  -e "s/^sha256sums_x86_64=.*/sha256sums_x86_64=('${x64_sum}')/" \
  -e "s/^sha256sums_aarch64=.*/sha256sums_aarch64=('${arm64_sum}')/" \
  "$PKGBUILD_PATH"

if [[ $ver != "$current_ver" ]]; then
  sed -i -E 's/^pkgrel=.*/pkgrel=1/' "$PKGBUILD_PATH"
fi

# A recipe reshaped by a later sync would leave one of those seds matching
# nothing, which would ship the new version under the old checksum.
for pinned in "pkgver=${ver}" "_build=${build}" "sha256sums_x86_64=('${x64_sum}')" "sha256sums_aarch64=('${arm64_sum}')"; do
  grep -qxF "$pinned" "$PKGBUILD_PATH" || {
    echo "Error: PKGBUILD does not carry '${pinned%%=*}' after the rewrite" >&2
    exit 1
  }
done

echo "$ver-$build"
echo "x86_64 $x64_sum"
echo "aarch64 $arm64_sum"
