#!/bin/bash
set +x
set -euo pipefail

export qa_account_name='Juju QA' qa_region=eastus
configured_subscription=''
case "$#:${1:-}" in
  0:) report=false ;;
  1:--report-qa) report=true ;;
  *) echo 'Usage: azure-cleanup.sh [--report-qa]' >&2; exit 2 ;;
esac

uuid='^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$'
if ! "$report"; then
  command -v yq >/dev/null || sudo snap install yq
  creds="$CLOUD_CITY/credentials.yaml"
  configured_subscription=$(uuid=$uuid yq -er '.credentials.azure.credentials.subscription-id | select(test(strenv(uuid)))' < "$creds")
  client=$(yq -er '.credentials.azure.credentials.application-id' < "$creds")
  password=$(yq -er '.credentials.azure.credentials.application-password' < "$creds")
  AZURE_CONFIG_DIR=$(mktemp -d); export AZURE_CONFIG_DIR
  trap 'rm -rf -- "$AZURE_CONFIG_DIR"' EXIT
  if ! az login --service-principal -u "$client" -p "$password" --tenant "$AZURE_TENANT" --output none >/dev/null 2>&1; then
    echo 'Azure login failed' >&2; exit 1
  fi
  unset password
fi
qa=$(az account show --subscription "$qa_account_name" --output json | uuid=$uuid yq -p=json -er 'select(.name == strenv(qa_account_name) and .state == "Enabled") | .id | select(test(strenv(uuid)))')
[[ $qa =~ $uuid && ${qa,,} != "${configured_subscription,,}" ]] || { echo 'Unsafe QA subscription' >&2; exit 1; }

# Print one tab-separated row per Azure record; fail if the command or parsing fails.
list_rows() {
  local fields=$1; shift
  az "$@" --output json | yq ea -p=json -r '
    [.] | select(length == 1 and (.[0] | tag) == "!!seq") // error("expected Azure list") |
    .[0][] |
    '"$fields"' |
    (select(all_c(to_string | test("[[:cntrl:]]") | not)) // error("invalid Azure row")) |
    @tsv'
}

# Print true if all members are in scope and at least one is four hours old or older.
old_enough() {
  local prefix="/subscriptions/${1,,}/resourcegroups/${2,,}/providers/" region=$3
  local rows id location dated created old=false
  local member_path='^[^/]+(/[^/]+/[^/]+)+$' # provider followed by type/name pairs
  rows=$(list_rows '[.id, (.location // "-"), has("createdTime"), ((.createdTime | select(. != null) | to_unix) // "-")]' \
    resource list --subscription "$1" --resource-group "$2") || return
  while IFS=$'\t' read -r id location dated created; do
    [[ ${id,,} == "$prefix"* && ${id:${#prefix}} =~ $member_path && $dated == true &&
       ( -z $region || ${location,,} == "$region" ) ]] || { echo false; return; }
    if [[ $created != - ]] && (( created <= cutoff )); then old=true; fi
  done <<< "$rows"
  echo "$old"
}

# Preview matching groups or queue them for deletion after both subscriptions are scanned.
collect_candidate_groups() {
  local sub=$1 region=${2:-} groups group id location eligible
  groups=$(list_rows '[.id, .name, .location]' group list --subscription "$sub")
  while IFS=$'\t' read -r id group location; do
    [[ $group =~ ^[[:alnum:]_.\(\)-]+$ ]] || continue
    [[ $id == *juju-* ]] || continue
    [[ ${id,,} == "/subscriptions/${sub,,}/resourcegroups/${group,,}" ]] || continue
    [[ -z $region || ${location,,} == "$region" ]] || continue
    eligible=$(old_enough "$sub" "$group" "$region")
    if [[ $eligible != true ]]; then
      echo "skipping $group"
    elif "$report"; then
      echo "would delete $sub/$group"
    else
      targets+=("$sub/$group")
    fi
  done <<< "$groups"
}

cutoff=$(date -u +%s); cutoff=$((cutoff - 4 * 3600))
targets=()
if ! "$report"; then collect_candidate_groups "$configured_subscription"; fi
collect_candidate_groups "$qa" "$qa_region"

# Both subscriptions have been scanned. Recheck QA immediately before deletion.
for target in "${targets[@]}"; do
  sub=${target%%/*}; group=${target#*/}
  if [[ $sub == "$qa" ]]; then
    current=$(az group show --subscription "$sub" --resource-group "$group" --output json |
      id="/subscriptions/$sub/resourceGroups/$group" name=$group yq -p=json -r '
        (.id | downcase) == (strenv(id) | downcase) and .name == strenv(name) and (.location | downcase) == strenv(qa_region)')
    [[ $current == true ]] || { echo "skipping $group"; continue; }
    eligible=$(old_enough "$sub" "$group" "$qa_region")
    [[ $eligible == true ]] || { echo "skipping $group"; continue; }
  fi
  echo "deleting $target"
  az group delete --subscription "$sub" --resource-group "$group" -f Microsoft.Compute/virtualMachineScaleSets -f Microsoft.Compute/virtualMachines -y
done
