#!/bin/sh
# Configure Fleet policies after Kibana is available.  This script deliberately
# fails on configuration errors: a successful Job must mean Fleet is usable.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
KIBANA_URL="${KIBANA_URL:-https://kibana-kb-http.elastic-system.svc:5601}"
USERNAME="elastic"
PASSWORD="${ES_PASSWORD:-}"
FLEET_SERVER_POLICY_ID="${FLEET_SERVER_POLICY_ID:-eck-fleet-server}"
POLICY_MAP_FILE=$(mktemp)

cleanup() {
  rm -f "$POLICY_MAP_FILE"
}
trap cleanup EXIT

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "$1 is required"
}

require_command curl
require_command jq
[ -n "$PASSWORD" ] || fail "ES_PASSWORD is empty"

request() {
  method=$1
  path=$2
  output_file=$3
  payload=${4:-}

  if [ -n "$payload" ]; then
    curl -sS -k -u "${USERNAME}:${PASSWORD}" \
      -X "$method" \
      -H 'Content-Type: application/json' \
      -H 'kbn-xsrf: true' \
      -d "$payload" \
      -o "$output_file" \
      -w '%{http_code}' \
      "${KIBANA_URL}${path}"
  else
    curl -sS -k -u "${USERNAME}:${PASSWORD}" \
      -X "$method" \
      -H 'kbn-xsrf: true' \
      -o "$output_file" \
      -w '%{http_code}' \
      "${KIBANA_URL}${path}"
  fi
}

wait_for_kibana() {
  attempts=0
  max_attempts="${KIBANA_READY_ATTEMPTS:-180}"

  while :; do
    status_file=$(mktemp)
    status_code=$(request GET /api/status "$status_file") || status_code=000
    if [ "$status_code" = 200 ] && jq -e '.status.overall.level == "available" or .status.overall.state == "green"' "$status_file" >/dev/null 2>&1; then
      rm -f "$status_file"
      return
    fi
    rm -f "$status_file"

    attempts=$((attempts + 1))
    [ "$attempts" -lt "$max_attempts" ] || fail "Kibana was not ready after ${max_attempts} attempts"
    echo "Waiting for Kibana... attempt ${attempts}/${max_attempts}"
    sleep 10
  done
}

get_agent_policy_id_by_name() {
  name=$1
  response_file=$(mktemp)
  code=$(request GET '/api/fleet/agent_policies?perPage=1000' "$response_file") || code=000
  [ "$code" = 200 ] || {
    cat "$response_file" >&2 || true
    rm -f "$response_file"
    fail "cannot list Fleet agent policies (HTTP ${code})"
  }
  jq -r --arg name "$name" '[.items[]? | select(.name == $name) | .id][0] // empty' "$response_file"
  rm -f "$response_file"
}

ensure_agent_policy() {
  name=$1
  payload=$2
  policy_id=$(get_agent_policy_id_by_name "$name")
  response_file=$(mktemp)

  if [ -n "$policy_id" ]; then
    echo "Updating agent policy: ${name} (${policy_id})" >&2
    code=$(request PUT "/api/fleet/agent_policies/${policy_id}" "$response_file" "$payload") || code=000
  else
    echo "Creating agent policy: ${name}" >&2
    code=$(request POST /api/fleet/agent_policies "$response_file" "$payload") || code=000
  fi

  if [ "$code" != 200 ] && [ "$code" != 201 ]; then
    cat "$response_file" >&2 || true
    rm -f "$response_file"
    fail "cannot configure agent policy '${name}' (HTTP ${code})"
  fi

  if [ -z "$policy_id" ]; then
    policy_id=$(jq -r '.item.id // .id // empty' "$response_file")
  fi
  rm -f "$response_file"
  [ -n "$policy_id" ] || fail "Kibana did not return an ID for agent policy '${name}'"
  printf '%s\n' "$policy_id"
}

ensure_fleet_server_policy() {
  response_file=$(mktemp)
  code=$(request GET "/api/fleet/agent_policies/${FLEET_SERVER_POLICY_ID}" "$response_file") || code=000
  if [ "$code" = 200 ]; then
    rm -f "$response_file"
    echo "Fleet Server policy '${FLEET_SERVER_POLICY_ID}' is available"
    return
  fi

  cat "$response_file" >&2 || true
  rm -f "$response_file"
  fail "Fleet Server policy '${FLEET_SERVER_POLICY_ID}' was not created by Kibana preconfiguration (HTTP ${code})"
}

get_policy_id_by_name() {
  lookup_name=$1
  awk -F '\t' -v name="$lookup_name" '$1 == name { print $2; exit }' "$POLICY_MAP_FILE"
}

ensure_package_policy() {
  policy=$1
  policy_name=$(printf '%s\n' "$policy" | jq -r '.name // empty')
  [ -n "$policy_name" ] || fail "package policy is missing a name"

  target_names=$(printf '%s\n' "$policy" | jq -r '
    if (.agent_policies? | type) == "array" then .agent_policies[]
    elif (.agent_policy? | type) == "string" then .agent_policy
    else empty
    end')
  [ -n "$target_names" ] || target_names=$FIRST_AGENT_POLICY_NAME

  target_ids=''
  old_ifs=$IFS
  IFS='
'
  for target_name in $target_names; do
    target_id=$(get_policy_id_by_name "$target_name")
    [ -n "$target_id" ] || fail "package policy '${policy_name}' references unknown agent policy '${target_name}'"
    target_ids="${target_ids}${target_id}
"
  done
  IFS=$old_ifs

  target_ids_json=$(printf '%s' "$target_ids" | jq -R -s 'split("\n") | map(select(length > 0))')
  target_count=$(printf '%s\n' "$target_ids_json" | jq 'length')

  response_file=$(mktemp)
  code=$(request GET '/api/fleet/package_policies?perPage=1000' "$response_file") || code=000
  [ "$code" = 200 ] || {
    cat "$response_file" >&2 || true
    rm -f "$response_file"
    fail "cannot list Fleet package policies (HTTP ${code})"
  }
  existing_id=$(jq -r --arg name "$policy_name" '[.items[]? | select(.name == $name) | .id][0] // empty' "$response_file")
  rm -f "$response_file"

  if [ "$target_count" -gt 1 ]; then
    payload=$(printf '%s\n' "$policy" | jq -c --argjson ids "$target_ids_json" 'del(.agent_policy, .agent_policies, .policy_id) + {policy_ids: $ids}')
  else
    target_id=$(printf '%s\n' "$target_ids_json" | jq -r '.[0]')
    payload=$(printf '%s\n' "$policy" | jq -c --arg pid "$target_id" 'del(.agent_policy, .agent_policies, .policy_ids) + {policy_id: $pid}')
  fi

  response_file=$(mktemp)
  if [ -n "$existing_id" ]; then
    echo "Updating package policy: ${policy_name} (${existing_id})"
    code=$(request PUT "/api/fleet/package_policies/${existing_id}" "$response_file" "$payload") || code=000
  else
    echo "Creating package policy: ${policy_name}"
    code=$(request POST /api/fleet/package_policies "$response_file" "$payload") || code=000
  fi
  if [ "$code" != 200 ] && [ "$code" != 201 ]; then
    cat "$response_file" >&2 || true
    rm -f "$response_file"
    fail "cannot configure package policy '${policy_name}' (HTTP ${code})"
  fi
  rm -f "$response_file"
}

echo '=== Bootstrapping Fleet configurations ==='
wait_for_kibana

agent_policy_count=$(jq 'length' "$SCRIPT_DIR/agent-policies.json") || fail 'cannot read agent-policies.json'
[ "$agent_policy_count" -gt 0 ] || fail 'agent-policies.json is empty'
FIRST_AGENT_POLICY_NAME=''

i=0
while [ "$i" -lt "$agent_policy_count" ]; do
  # --argjson makes the shell loop counter available to jq as $i.
  policy_payload=$(jq -c --argjson i "$i" '.[$i]' "$SCRIPT_DIR/agent-policies.json") || fail "cannot read agent policy at index ${i}"
  policy_name=$(printf '%s\n' "$policy_payload" | jq -r '.name // empty')
  [ -n "$policy_name" ] || fail "agent policy at index ${i} is missing a name"

  [ -n "$FIRST_AGENT_POLICY_NAME" ] || FIRST_AGENT_POLICY_NAME=$policy_name
  policy_id=$(ensure_agent_policy "$policy_name" "$policy_payload")
  printf '%s\t%s\n' "$policy_name" "$policy_id" >> "$POLICY_MAP_FILE"
  i=$((i + 1))
done

ensure_fleet_server_policy

echo 'Ensuring package policies exist...'
while IFS= read -r package_policy; do
  ensure_package_policy "$package_policy"
done <<EOF
$(jq -c '.[]' "$SCRIPT_DIR/package-policies.json")
EOF

echo 'Fleet bootstrap completed successfully.'
