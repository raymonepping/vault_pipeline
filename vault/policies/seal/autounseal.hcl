# autounseal (vault-s): the only thing a cluster node's seal token may do.
path "transit/encrypt/autounseal" {
  capabilities = ["update"]
}

path "transit/decrypt/autounseal" {
  capabilities = ["update"]
}

# The node renews its own periodic seal token. Without these two paths the
# token is never renewed and dies at its period, silently: every node then
# fails to start with 403 on transit/encrypt (found 2026-12-15 after 34 days
# off; vault_dance, vault_handshake and vault_sync had the same gap).
path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/renew-self" {
  capabilities = ["update"]
}
