#!/bin/bash
# Lets makepkg read maitrios' own repositories once they are private, without
# handing the token to any build() code.
#
#   maitrios-sources.sh setup                   as root, with MAITRIOS_TOKEN
#   maitrios-sources.sh prefetch <recipe dir>... as the build user
#   maitrios-sources.sh teardown                as root
#
# setup makes git send the token to https://github.com/maitrios/ and gives
# makepkg a download agent that fetches maitrios release assets through the
# API. prefetch downloads the sources of every recipe that names
# github.com/maitrios (makepkg --verifysource runs no prepare() or build()),
# and teardown forgets the token before the build starts. makepkg then finds
# the files already downloaded, and only warns when it can't refresh a git
# mirror. MAITRIOS_TOKEN is an App installation token with Contents: read on
# maitrios. Without it every command does nothing, so the public repos keep
# building anonymously.
set -euo pipefail

token_file=/etc/maitrios-token
agent=/usr/local/bin/maitrios-dlagent
conf=/etc/makepkg.conf.d/maitrios.conf

setup() {
  [[ -n ${MAITRIOS_TOKEN:-} ]] || { echo "maitrios-sources: no MAITRIOS_TOKEN; maitrios repos are read anonymously"; return 0; }
  command -v jq >/dev/null || pacman -S --needed --noconfirm --noprogressbar jq >/dev/null
  # The build user has to read it; the container is thrown away after the job.
  install -m 644 /dev/null "$token_file"
  printf '%s' "$MAITRIOS_TOKEN" >"$token_file"
  git config --system http.https://github.com/maitrios/.extraheader \
    "AUTHORIZATION: basic $(printf 'x-access-token:%s' "$MAITRIOS_TOKEN" | base64 -w0)"
  cat >"$agent" <<'AGENT'
#!/bin/bash
# makepkg's https download agent while maitrios-sources.sh is set up. A private
# repo's release download URL only answers a browser session, so maitrios
# release assets come through the API instead. Everything else is makepkg's
# default curl line.
set -euo pipefail
out=$1 url=$2
token=$(cat /etc/maitrios-token 2>/dev/null || true)
if [[ -n $token && $url =~ ^https://github\.com/maitrios/([^/]+)/releases/download/([^/]+)/([^/]+)$ ]]; then
  repo=${BASH_REMATCH[1]} tag=${BASH_REMATCH[2]} name=${BASH_REMATCH[3]}
  id=$(curl -fsSL --retry 3 -H "Authorization: Bearer $token" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/maitrios/$repo/releases/tags/$tag" |
    jq -r --arg n "$name" '.assets[] | select(.name == $n) | .id')
  [[ -n $id ]] || { echo "no asset $name on maitrios/$repo $tag" >&2; exit 1; }
  exec curl -qgfL --retry 3 --retry-delay 3 -H "Authorization: Bearer $token" -H 'Accept: application/octet-stream' \
    -o "$out" "https://api.github.com/repos/maitrios/$repo/releases/assets/$id"
fi
exec /usr/bin/curl -qgb "" -fLC - --retry 3 --retry-delay 3 -o "$out" "$url"
AGENT
  chmod 755 "$agent"
  mkdir -p "$(dirname "$conf")"
  (
    # shellcheck disable=SC1091
    source /etc/makepkg.conf
    echo 'DLAGENTS=('
    for a in "${DLAGENTS[@]}"; do
      [[ $a == https::* ]] && a="https::$agent %o %u"
      printf '  %q\n' "$a"
    done
    echo ')'
  ) >"$conf"
}

prefetch() {
  [[ -f $token_file ]] || return 0
  local d status=0
  for d in "$@"; do
    grep -q 'github\.com/maitrios/' "$d/PKGBUILD" 2>/dev/null || continue
    if ! (cd "$d" && makepkg --verifysource --noconfirm --noprogressbar --skippgpcheck) >"/tmp/prefetch-$(basename "$d").log" 2>&1; then
      echo "::warning::could not prefetch the sources of $(basename "$d"); its build will fail without them"
      tail -5 "/tmp/prefetch-$(basename "$d").log"
      status=1
    fi
  done
  return "$status"
}

teardown() {
  rm -f "$token_file" "$conf" "$agent"
  git config --system --unset-all http.https://github.com/maitrios/.extraheader 2>/dev/null || true
}

cmd=${1:-}
shift || true
case $cmd in
  setup) setup ;;
  prefetch) prefetch "$@" ;;
  teardown) teardown ;;
  *) echo "usage: maitrios-sources.sh setup | prefetch <recipe dir>... | teardown" >&2; exit 2 ;;
esac
