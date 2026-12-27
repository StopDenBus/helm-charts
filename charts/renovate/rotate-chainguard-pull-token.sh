#!/usr/bin/env bash
# Creates a new Chainguard pull token and writes it to Vault, so that Renovate can look up
# the tags of private cgr.dev images. Pull tokens are valid for at most 30 days on the
# Starter plan, run this script at least every 3 weeks.
#
# Requires: chainctl (logged in, `chainctl auth login`), vault (VAULT_ADDR, VAULT_TOKEN), jq, curl
#
# Vault: <VAULT_MOUNT>/<VAULT_PATH>, properties cgr_identity_id and cgr_token
# Other properties of the secret stay untouched. The token is never printed or passed on a command line.

# shellcheck disable=SC1091
. "$HOME/bin/shflags"

DEFINE_string 'parent' 'gusek' 'Chainguard-Organisation des Pull-Tokens' 'p'
DEFINE_string 'name' 'renovate-cluster' 'Name des Pull-Tokens, aeltere Tokens mit diesem Namen werden geloescht' 'n'
DEFINE_string 'ttl' '720h' 'Laufzeit, 720h ist das Maximum im Starter-Plan' 't'
DEFINE_string 'mount' 'secrets' 'Vault-Mount' 'm'
DEFINE_string 'path' 'kubernetes/renovate' 'Vault-Pfad' 'v'
DEFINE_string 'image' 'python' 'Image der Organisation, mit dem das neue Token geprueft wird' 'i'
DEFINE_boolean 'cleanup' true 'Aeltere Pull-Tokens mit gleichem Namen loeschen (--nocleanup zum Behalten)' 'c'
DEFINE_boolean 'dry_run' false 'Nur anzeigen, nichts anlegen' 'd'

FLAGS_HELP="USAGE: $0 [flags]

Erzeugt einen neuen Chainguard-Pull-Token und schreibt ihn nach Vault.
Voraussetzungen: chainctl (angemeldet), vault (VAULT_ADDR, VAULT_TOKEN), jq, curl."

FLAGS "$@" || exit 1
eval set -- "${FLAGS_ARGV}"
if [ "$#" -gt 0 ]; then
    echo "Unerwartete Argumente: $*" >&2
    flags_help >&2
    exit 1
fi

set -euo pipefail

CHAINGUARD_PARENT="$FLAGS_parent"
TOKEN_NAME="$FLAGS_name"
TOKEN_TTL="$FLAGS_ttl"
VAULT_MOUNT="$FLAGS_mount"
VAULT_PATH="$FLAGS_path"
VERIFY_IMAGE="$FLAGS_image"
CLEANUP=false
[ "$FLAGS_cleanup" = "$FLAGS_TRUE" ] && CLEANUP=true
DRY_RUN=false
[ "$FLAGS_dry_run" = "$FLAGS_TRUE" ] && DRY_RUN=true

for cmd in chainctl vault jq curl; do
    command -v "$cmd" >/dev/null || { echo "Missing command: $cmd" >&2; exit 1; }
done

# chainctl prints informational lines before the JSON document
json_only() {
    sed -n '/^{/,$p'
}

echo "Chainguard organization: ${CHAINGUARD_PARENT}"
echo "Pull token name:         ${TOKEN_NAME} (ttl ${TOKEN_TTL})"
echo "Vault:                   ${VAULT_MOUNT}/${VAULT_PATH}"

if [ "$DRY_RUN" = true ]; then
    echo "Dry run, nothing created."
    exit 0
fi

vault token lookup >/dev/null || { echo "Vault login missing or expired (VAULT_ADDR, VAULT_TOKEN)" >&2; exit 1; }

echo "Creating pull token ..."
created=$(chainctl auth pull-token create \
    --parent "$CHAINGUARD_PARENT" \
    --name "$TOKEN_NAME" \
    --ttl "$TOKEN_TTL" \
    --repository oci \
    --output json | json_only)

identity_id=$(jq -er '.identity_id' <<<"$created")
token=$(jq -er '.token' <<<"$created")
unset created

echo "Verifying the new token against cgr.dev ..."
org_id="${identity_id%%/*}"
status=$(curl -s -o /dev/null -w '%{http_code}' \
    --user "${identity_id}:${token}" \
    "https://cgr.dev/token?service=cgr.dev&scope=repository:${org_id}/${VERIFY_IMAGE}:pull")
if [ "$status" != "200" ]; then
    echo "The new token was rejected by cgr.dev (HTTP ${status}), Vault was not changed." >&2
    echo "Delete the pull token ${identity_id} with: chainctl iam identities delete ${identity_id}" >&2
    exit 1
fi

echo "Writing to Vault ..."
jq -n --arg id "$identity_id" --arg token "$token" \
    '{cgr_identity_id: $id, cgr_token: $token}' \
    | vault kv patch -mount="$VAULT_MOUNT" "$VAULT_PATH" - >/dev/null
unset token

if [ "$CLEANUP" = true ]; then
    echo "Deleting older pull tokens named '${TOKEN_NAME}' ..."
    old_ids=$(chainctl auth pull-token list --parent "$CHAINGUARD_PARENT" --output json | json_only \
        | jq -r --arg name "$TOKEN_NAME" --arg new "$identity_id" \
            '.items[] | select(.name == $name and .id != $new) | .id')
    for old_id in $old_ids; do
        chainctl iam identities delete "$old_id" --yes >/dev/null
        echo "  deleted ${old_id}"
    done
fi

echo "Done. New pull token: ${identity_id}"
echo "The ExternalSecret picks it up within a minute, Renovate uses it from the next run."
