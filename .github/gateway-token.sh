#!/bin/bash
# A short-lived token for https://pkgs.maitri.k7.dev, so a workflow's pacman can
# read the [maitri] channels once maitri-pkgs is private.
#
#   gateway-token.sh mint           prints the token (the job needs id-token: write)
#   gateway-token.sh revoke <token>
#   gateway-token.sh server <channel> [token]   prints the [maitri] Server URL
#
# mint swaps the job's GitHub Actions OIDC token, with the gateway as its
# audience, for a maitri token that lasts a few hours (POST /auth/ci). server
# prints the gateway URL with the token in it, or the channel's GitHub release
# URL when there is no token, so a job keeps working before the gateway is
# switched on.
set -euo pipefail

gateway=${MAITRI_GATEWAY:-https://pkgs.maitri.k7.dev}

case ${1:-} in
  mint)
    : "${ACTIONS_ID_TOKEN_REQUEST_URL:?the job needs permissions: id-token: write}"
    oidc=$(curl -fsS --retry 3 -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
      "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$gateway" | jq -r .value)
    echo "::add-mask::$oidc" >&2
    token=$(jq -n --arg t "$oidc" '{oidc_token: $t}' |
      curl -fsS --retry 3 -X POST -H 'Content-Type: application/json' --data-binary @- "$gateway/auth/ci" |
      jq -r .token)
    [[ $token == mtr_* ]] || { echo "the gateway gave no token" >&2; exit 1; }
    echo "::add-mask::$token" >&2
    printf '%s\n' "$token"
    ;;
  revoke)
    curl -fsS -X POST -u "maitri:${2:?usage: gateway-token.sh revoke <token>}" "$gateway/auth/revoke" >/dev/null
    ;;
  server)
    channel=${2:?usage: gateway-token.sh server <channel> [token]}
    if [[ -n ${3:-} ]]; then
      printf 'https://maitri:%s@%s/%s\n' "$3" "${gateway#https://}" "$channel"
    else
      printf 'https://github.com/maitrios/maitri-pkgs/releases/download/%s\n' "$channel"
    fi
    ;;
  *) echo "usage: gateway-token.sh mint | revoke <token> | server <channel> [token]" >&2; exit 2 ;;
esac
