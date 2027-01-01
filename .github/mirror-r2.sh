#!/bin/bash
# Mirror one channel, as publish-channel.sh just left it in /work/repo, to the
# private R2 bucket that https://pkgs.maitri.k7.dev serves to signed-in
# machines.
#
#   mirror-r2.sh <stable|edge> [maitri.gpg]
#
# Keys are <channel>/<file>, the same names as the release assets. The order
# matches publish-channel.sh: packages and signatures first, then the
# databases, then stale objects, so a machine mid-update never reads a
# database that names a file the bucket doesn't have yet. A file is uploaded
# only when its MD5 differs from the object's ETag (single-part uploads keep
# the ETag an MD5). With a keyring file it also publishes keyring/maitri.gpg,
# which the gateway serves without a login.
#
# Needs the aws CLI, jq, and R2_BUCKET, R2_ENDPOINT, R2_ACCESS_KEY_ID and
# R2_SECRET_ACCESS_KEY.
set -euo pipefail

channel=${1:?usage: mirror-r2.sh <stable|edge> [maitri.gpg]}
keyring=${2:-}
: "${R2_BUCKET:?R2_BUCKET is not set}"
: "${R2_ENDPOINT:?R2_ENDPOINT is not set}"
: "${R2_ACCESS_KEY_ID:?R2_ACCESS_KEY_ID is not set}"
: "${R2_SECRET_ACCESS_KEY:?R2_SECRET_ACCESS_KEY is not set}"
export AWS_ACCESS_KEY_ID=$R2_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY=$R2_SECRET_ACCESS_KEY AWS_DEFAULT_REGION=auto
# aws CLI 2.23 started sending CRC checksums on every request, which R2 has
# rejected; Cloudflare's guidance is to only send them where S3 requires one.
export AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required

s3() { aws s3api --endpoint-url "$R2_ENDPOINT" "$@"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
max_single=$((5 * 1024 * 1024 * 1024))

listing() {
  s3 list-objects-v2 --bucket "$R2_BUCKET" --prefix "$1" --output json |
    jq -r '.Contents[]? | [.Key, (.ETag | gsub("\""; ""))] | @tsv'
}

# put_changed <prefix> <file>...
put_changed() {
  local prefix=$1 f sum have uploaded=0
  shift
  for f in "$@"; do
    (( $(stat -c %s -- "$f") < max_single )) || { echo "::error::$f is over R2's 5 GiB single-upload limit" >&2; return 1; }
    sum=$(md5sum -- "$f" | cut -d' ' -f1)
    have=$(awk -F'\t' -v k="$prefix$(basename -- "$f")" '$1 == k { print $2 }' "$tmp/remote.tsv")
    [[ $have == "$sum" ]] && continue
    s3 put-object --bucket "$R2_BUCKET" --key "$prefix$(basename -- "$f")" --body "$f" \
      --content-type application/octet-stream >/dev/null
    uploaded=$((uploaded + 1))
  done
  echo "uploaded $uploaded of $# files under $prefix"
}

cd /work/repo
shopt -s nullglob
listing "$channel/" >"$tmp/remote.tsv"

packages=(*.pkg.tar.zst *.sig)
databases=(maitri.db maitri.db.tar.gz maitri.files maitri.files.tar.gz)
for f in "${databases[@]}"; do [[ -f $f ]] || { echo "::error::$f is missing from /work/repo" >&2; exit 1; }; done

put_changed "$channel/" "${packages[@]}"
put_changed "$channel/" "${databases[@]}"

printf '%s\n' "${packages[@]}" "${databases[@]}" | sed "s|^|$channel/|" | sort >"$tmp/keep.txt"
cut -f1 "$tmp/remote.tsv" | sort | comm -23 - "$tmp/keep.txt" >"$tmp/stale.txt"
if [[ -s $tmp/stale.txt ]]; then
  echo "deleting $(wc -l <"$tmp/stale.txt") stale objects under $channel/"
  split -l 1000 "$tmp/stale.txt" "$tmp/stale."
  for batch in "$tmp"/stale.??; do
    jq -Rn '{Objects: [inputs | {Key: .}], Quiet: true}' <"$batch" >"$batch.json"
    s3 delete-objects --bucket "$R2_BUCKET" --delete "file://$batch.json" >/dev/null
  done
fi

if [[ -n $keyring ]]; then
  listing keyring/ >"$tmp/remote.tsv"
  cp -- "$keyring" "$tmp/maitri.gpg"
  put_changed keyring/ "$tmp/maitri.gpg"
fi
