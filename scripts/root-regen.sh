#!/usr/bin/env bash
# scripts/root-regen.sh [--revoke] <seal|vault> (make root-regen CLUSTER= [WINDOW=1])
#
# Only when the operator asks (D6). Runs `vault operator generate-root` with a
# one-time password and the saved unseal key (seal) or recovery key (vault),
# and writes the root token to .secrets/vault/root-<cluster> (0600). It
# prints where the token is, never the token. --revoke revokes and deletes it.
set -euo pipefail
umask 077
# shellcheck source=scripts/common.sh
source "$(dirname -- "$0")/common.sh"

revoke=false
if [ "${1:-}" = --revoke ]; then
  revoke=true
  shift
fi
cluster=${1:?Usage: root-regen.sh [--revoke] seal|vault}
case "$cluster" in
seal) vault_node vault-s ;;
vault) vault_cluster ;;
*)
  echo "root-regen: unknown cluster $cluster (seal|vault)" >&2
  exit 64
  ;;
esac
out="$VPIP_STATE/root-$cluster"

if [ "$revoke" = true ]; then
  [ -s "$out" ] || {
    echo "root-regen: no regenerated root token for $cluster"
    exit 0
  }
  VAULT_TOKEN=$(cat "$out") vault token revoke -self >/dev/null 2>&1 || true
  rm -f "$out"
  echo "root-regen: $cluster root token revoked and ${out#"$VPIP_ROOT"/} deleted"
  exit 0
fi

# Vault 2.0: generate-root needs a token as well as the key share
# (HCSEC-2026-08). The Ansible token of that cluster holds sys/generate-root/*.
#
# WINDOW=1, when that token is dead too (every scoped token is periodic, 768h:
# a lab left off for over 32 days has none left): for the seconds this takes,
# the cluster's config gets enable_unauthenticated_access = ["generate-root"]
# and a SIGHUP, then its exact bytes back and another SIGHUP, on every exit
# path (the same window as vault_dance's seal-admin-grant). The listeners are
# on loopback only; the key share is still needed.
if [ "${WINDOW:-0}" = 1 ]; then
  if [ "$cluster" = seal ]; then nodes=(vault-s); else read -r -a nodes <<<"$VPIP_CLUSTER_NODES"; fi
  declare -A orig=()
  for n in "${nodes[@]}"; do
    # SIGHUP needs a running container: refuse before touching any config.
    [ "$(podman inspect -f '{{.State.Running}}' "$(vault_container "$n")" 2>/dev/null)" = true ] || {
      echo "root-regen: $n is not running; start it first (make seal-token-rotate NODE=$n if its seal token is dead)" >&2
      exit 1
    }
    cfg="$VPIP_ROOT/vault/$n/config.hcl"
    grep -q enable_unauthenticated_access "$cfg" && {
      echo "root-regen: ${cfg#"$VPIP_ROOT"/} already holds enable_unauthenticated_access; restore it by hand first" >&2
      exit 1
    }
    # Exact bytes, written back in place: the file is a single-file bind mount.
    orig[$n]=$(
      cat "$cfg"
      echo x
    )
  done
  hup() { for n in "${nodes[@]}"; do podman kill --signal HUP "$(vault_container "$n")" >/dev/null; done; sleep 2; }
  open_to_anyone() { (unset VAULT_TOKEN && vault read sys/generate-root/attempt >/dev/null 2>&1); }
  close_window() {
    for n in "${nodes[@]}"; do printf '%s' "${orig[$n]%x}" >"$VPIP_ROOT/vault/$n/config.hcl"; done
    hup
    if open_to_anyone; then
      echo "root-regen: WARNING: generate-root still answers without a token; check the config and SIGHUP" >&2
    else
      echo "root-regen: window closed: generate-root needs a token again"
    fi
  }
  trap close_window EXIT
  for n in "${nodes[@]}"; do
    printf '\n# TEMPORARY (make root-regen WINDOW=1): removed again by the script.\nenable_unauthenticated_access = ["generate-root"]\n' >>"$VPIP_ROOT/vault/$n/config.hcl"
  done
  hup
  open_to_anyone || {
    echo "root-regen: generate-root did not open after SIGHUP" >&2
    exit 1
  }
  echo "root-regen: window open for this generate-root only"
  unset VAULT_TOKEN
elif [ "$cluster" = seal ]; then vault_token ansible-seal; else vault_token ansible-platform; fi
[ ! -s "$out" ] || {
  echo "root-regen: ${out#"$VPIP_ROOT"/} already exists; make root-revoke CLUSTER=$cluster first" >&2
  exit 1
}
if [ "$cluster" = seal ]; then
  key=$(vault_init_field seal '.unseal_keys_b64[0]')
else
  key=$(vault_init_field vault '.recovery_keys_b64[0]')
fi
vault operator generate-root -cancel >/dev/null 2>&1 || true
otp=$(vault operator generate-root -generate-otp)
nonce=$(vault operator generate-root -init -otp="$otp" -format=json | jq -r '.nonce')
encoded=$(vault operator generate-root -nonce="$nonce" -format=json "$key" | jq -r '.encoded_token')
unset key
[ -n "$encoded" ] && [ "$encoded" != null ] || {
  echo "root-regen: generate-root did not complete" >&2
  exit 1
}
token=$(vault operator generate-root -decode="$encoded" -otp="$otp")
unset otp encoded
: >"$out"
chmod 600 "$out"
printf '%s' "$token" >"$out"
VAULT_TOKEN=$token vault token lookup >/dev/null
unset token VAULT_TOKEN
echo "root-regen: $cluster root token written to ${out#"$VPIP_ROOT"/} (0600). Revoke it with make root-revoke CLUSTER=$cluster."
