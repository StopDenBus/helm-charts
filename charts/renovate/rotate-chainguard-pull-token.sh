#!/usr/bin/env bash
# Creates a new Chainguard pull token and writes it to Vault, so that Renovate can look up
# the tags of private cgr.dev images. Pull tokens are valid for at most 30 days on the
# Starter plan, run this script at least every 3 weeks.
#
# Requires: chainctl (logged in, `chainctl auth login`), vault (VAULT_ADDR, VAULT_TOKEN), jq, curl
#
# Vault: <VAULT_MOUNT>/<VAULT_PATH>, properties cgr_identity_id and cgr_token
# Other properties of the secret stay untouched. The token is never printed or passed on a command line.

set -euo pipefail

CHAINGUARD_PARENT="${CHAINGUARD_PARENT:-gusek}"
TOKEN_NAME="${TOKEN_NAME:-renovate-cluster}"
TOKEN_TTL="${TOKEN_TTL:-720h}"
VAULT_MOUNT="${VAULT_MOUNT:-secrets}"
VAULT_PATH="${VAULT_PATH:-kubernetes/renovate}"
VERIFY_IMAGE="${VERIFY_IMAGE:-python}"

DRY_RUN=false
CLEANUP=true

usage() {
    cat <<USAGE
Usage: $(basename "$0") [--dry-run] [--no-cleanup]

  --dry-run     only show what would happen, create nothing
  --no-cleanup  keep older pull tokens named '${TOKEN_NAME}'

Environment (defaults in brackets):
  CHAINGUARD_PARENT [${CHAINGUARD_PARENT}]  organization of the pull token
  TOKEN_NAME        [${TOKEN_NAME}]  name of the pull token, older tokens with this name are deleted
  TOKEN_TTL         [${TOKEN_TTL}]   lifetime, 720h is the maximum on the Starter plan
  VAULT_MOUNT       [${VAULT_MOUNT}]
  VAULT_PATH        [${VAULT_PATH}]
  VERIFY_IMAGE      [${VERIFY_IMAGE}]  image of the organization used to verify the new token
USAGE
}

for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        --no-cleanup) CLEANUP=false ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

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
