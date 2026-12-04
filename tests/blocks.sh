#!/usr/bin/env bash
set -euo pipefail

# Checks the multi-block config format with a stubbed GitHub CLI; nothing reaches GitHub.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
export CALLS_FILE="$tmp_dir/calls"

# Records every call, then answers for the owners alpha, beta and gamma (owner part matched case-insensitively).
gh() {
  printf '%s\n' "$*" >> "$CALLS_FILE"
  local args
  args=$(printf ' %s ' "$*" | tr '[:upper:]' '[:lower:]')
  if [[ "$args" =~ \ users/(alpha|beta|gamma)\  ]]; then
    printf '%s\n' '{"type":"User"}'
  elif [[ "$args" =~ /users/(alpha|beta|gamma)/repos\? ]]; then
    printf '[{"name":"repo","full_name":"%s/repo"}]\n' "${BASH_REMATCH[1]}"
  elif [[ "$args" == */actions/permissions/workflow* ]]; then
    printf '%s\n' '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}'
  else
    printf 'Unexpected gh call: %s\n' "$*" >&2
    return 1
  fi
}
export -f gh

# run_script ARGS...: runs apply-settings.sh, leaving stdout/stderr/status in $tmp_dir/{out,err,rc} and the gh calls in $CALLS_FILE.
run_script() {
  : > "$CALLS_FILE"
  local rc=0
  bash "$script_dir/apply-settings.sh" "$@" > "$tmp_dir/out" 2> "$tmp_dir/err" || rc=$?
  printf '%s' "$rc" > "$tmp_dir/rc"
}
expect_ok() { [[ "$(cat "$tmp_dir/rc")" == 0 ]] || { cat "$tmp_dir/err" >&2; return 1; }; }
expect_fail() { [[ "$(cat "$tmp_dir/rc")" != 0 ]]; }
expect_no_calls() { [[ ! -s "$CALLS_FILE" ]]; }
section() { awk -v p="Processing: $1" '$0 == p {f=1; next} /^Processing: /{f=0} f' "$tmp_dir/err"; }

# alpha: workflow permissions "write"; beta: only the approval flag differs from the stubbed state.
cat > "$tmp_dir/two.json" <<'JSON'
[
  {"targets": ["alpha"],
   "defaults": {"workflow_permissions": {"mode": "upsert", "values": {"default_workflow_permissions": "write", "can_approve_pull_request_reviews": false}}},
   "rules": []},
  {"targets": ["beta"],
   "defaults": {"workflow_permissions": {"mode": "upsert", "values": {"default_workflow_permissions": "read", "can_approve_pull_request_reviews": true}},
                "actions_variables": {"mode": "skip"}},
   "rules": []}
]
JSON
run_script --dry-run --verbose "$tmp_dir/two.json"
expect_ok
[[ "$(section alpha/repo)" == *'default: read → write'* ]]
[[ "$(section alpha/repo)" == *'actions_variables: not configured, skipped'* ]]
[[ "$(section alpha/repo)" != *'can_approve'* ]]
[[ "$(section beta/repo)" == *'can_approve: false → true'* ]]
[[ "$(section beta/repo)" != *'default:'* ]]
[[ "$(section beta/repo)" == *'actions_variables: skipped'* ]]
grep -q 'Targets: alpha beta' "$tmp_dir/err"
printf '%s\n' 'PASS: each owner gets only its own block'

cat > "$tmp_dir/one.json" <<'JSON'
{"targets": ["alpha"], "defaults": {"workflow_permissions": {"mode": "upsert"}}, "rules": []}
JSON
run_script --dry-run "$tmp_dir/one.json"
expect_ok
grep -q 'Targets: alpha' "$tmp_dir/err"
printf '%s\n' 'PASS: single object config'

# One owner in two blocks (also with different case) fails before any API call.
for dup in alpha Alpha; do
  cat > "$tmp_dir/dup.json" <<JSON
[{"targets": ["alpha"]}, {"targets": ["beta", "$dup"]}]
JSON
  run_script --dry-run "$tmp_dir/dup.json"
  expect_fail
  expect_no_calls
  [[ "$(cat "$tmp_dir/err")" == "Error: Owner listed in more than one config block: alpha (blocks 1, 2)" ||
     "$(cat "$tmp_dir/err")" == "Error: Owner listed in more than one config block: Alpha (blocks 1, 2)" ]]
  # Also when a selection option would hide the duplicate.
  run_script --dry-run --target beta "$tmp_dir/dup.json"
  expect_fail
  expect_no_calls
done
printf '%s\n' 'PASS: duplicate owners are rejected before any API call'

# --target and --repo select the block that lists the owner, case-insensitively.
for args in "--target beta" "--repo beta/repo" "--target Beta"; do
  # shellcheck disable=SC2086
  run_script --dry-run --verbose $args "$tmp_dir/two.json"
  expect_ok
  [[ "$(section beta/repo)" == *'can_approve: false → true'* ]]
  [[ "$(section beta/repo)" != *'default:'* ]]
  [[ "$(grep -c 'alpha/repo' "$tmp_dir/err" || true)" == 0 ]]
done
printf '%s\n' 'PASS: --target and --repo select the block'

# An unlisted owner is accepted with one block and rejected with several.
run_script --dry-run --target gamma "$tmp_dir/one.json"
expect_ok
grep -q 'Processing: gamma/repo' "$tmp_dir/err"
run_script --dry-run --target gamma "$tmp_dir/two.json"
expect_fail
expect_no_calls
run_script --dry-run --repo gamma/repo "$tmp_dir/two.json"
expect_fail
expect_no_calls
printf '%s\n' 'PASS: unlisted owner handling'

# No owner to process, invalid JSON and an empty array are errors without API calls.
no_owner="Error: No owner to process (no targets in $tmp_dir/bad.json)"
bad_configs=(
  '{"targets": [], "defaults": {}}'
  '{"defaults": {}}'
  '[{"targets": []}, {"defaults": {}}]'
)
for bad in "${bad_configs[@]}"; do
  printf '%s\n' "$bad" > "$tmp_dir/bad.json"
  run_script --dry-run "$tmp_dir/bad.json"
  expect_fail
  expect_no_calls
  [[ "$(cat "$tmp_dir/err")" == "$no_owner" ]]
done
expected_errors=(
  '[]|Error: Config file has no blocks: @BAD@'
  '[1]|Error: Config block 1 must be an object'
  '{"targets": "alpha"}|Error: Config block 1: targets must be an array of non-empty strings'
  '[{"targets": ["alpha"]}, {"targets": [""]}]|Error: Config block 2: targets must be an array of non-empty strings'
  '{"targets": ["alpha"], "defaults": []}|Error: Config block 1: defaults must be an object and rules must be an array'
  '[{"targets": ["alpha"]}, {"targets": ["beta"], "rules": {}}]|Error: Config block 2: defaults must be an object and rules must be an array'
)
for entry in "${expected_errors[@]}"; do
  printf '%s\n' "${entry%%|*}" > "$tmp_dir/bad.json"
  expected="${entry#*|}"
  run_script --dry-run "$tmp_dir/bad.json"
  expect_fail
  expect_no_calls
  [[ "$(cat "$tmp_dir/err")" == "${expected//@BAD@/$tmp_dir/bad.json}" ]]
done

# The parser's own message is part of the error, so only the fixed parts are compared.
for bad in '{not json' '{"targets": ["alpha"]} {"targets": ["beta"]}'; do
  printf '%s\n' "$bad" > "$tmp_dir/bad.json"
  run_script --dry-run "$tmp_dir/bad.json"
  expect_fail
  expect_no_calls
  [[ "$(cat "$tmp_dir/err")" == "Error: Invalid JSON in config file: $tmp_dir/bad.json ("*")" ]]
done
printf '%s\n' 'PASS: empty or invalid configs are rejected'
