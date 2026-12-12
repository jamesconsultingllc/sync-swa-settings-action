#!/usr/bin/env bash
# Sync Azure Static Web Apps settings between environments. See README.md for the behaviour of both modes:
#   strict=false (default)  legacy sync, behaviour unchanged since v1.2.x
#   strict=true             add-only promotion of an explicit allowlist, fail-closed (see "Strict promotion" below)
#
# Inputs arrive through the environment (see action.yml), so they are never evaluated as shell code.
#
# Works with Bash 3.2+ (macOS's default): no inherit_errexit or mapfile, empty arrays are guarded for
# set -u, and failures inside $(...) are propagated explicitly with || return / || rc=$?.
set -euo pipefail

# Tracing would print inputs, including a pasted NAME=value in include-keys, so it stays off while they are read and
# for the whole of strict mode. Legacy mode gets an inherited trace back unless include-keys is in use.
case $- in *x*) inherited_xtrace=true ;; *) inherited_xtrace=false ;; esac
set +x
STRICT="${STRICT:-false}"
INCLUDE_KEYS="${INCLUDE_KEYS:-}"
# An inherited nocasematch (BASHOPTS or bash -O) would make "Production" compare equal to "production" and skip the
# exact-name lookup. Strict mode compares case-sensitively; legacy behaviour is left exactly as it was. The test uses
# [ ], which nocasematch does not affect, so STRICT=FALSE cannot slip into legacy mode.
if [ "$STRICT" != "false" ]; then shopt -u nocasematch; fi
if [[ "$inherited_xtrace" == "true" ]] && [[ "$STRICT" == "false" ]] && [[ -z "${INCLUDE_KEYS//[[:space:],]/}" ]]; then
  set -x
fi

write_outputs() {
  {
    echo "synced=$1"
    echo "source_to_target=$2"
    echo "target_to_source=$3"
  } >> "$GITHUB_OUTPUT"
}

# strict_fail PHASE CODE MESSAGE [EXIT_STATUS]: the only way strict mode reports a failure (see "Strict promotion").
strict_fail() {
  local msg="::error::Strict promotion failed (phase=$1, code=$2" suffix="; nothing was written"
  # After the write has started, the outcome is unknown, so never claim that nothing changed.
  if [[ "$1" == "write" ]]; then suffix=""; fi
  if [[ -n "${4:-}" ]]; then msg+=", exit-status=$4"; fi
  echo "$msg): $3$suffix"
  exit 1
}

# fail_input CODE MESSAGE: strict mode reports phase and code; legacy mode keeps its plain error line.
fail_input() {
  if [[ "$STRICT" == "true" ]]; then strict_fail input "$1" "$2"; fi
  echo "::error::$2"; exit 1
}

if [[ -z "$SWA_NAME" ]]; then fail_input SWA_NAME_REQUIRED "swa-name is required"; fi
if [[ -z "$RESOURCE_GROUP" ]]; then fail_input RESOURCE_GROUP_REQUIRED "resource-group is required"; fi
if [[ "$DIRECTION" != "one-way" ]] && [[ "$DIRECTION" != "two-way" ]]; then
  fail_input DIRECTION_INVALID "direction must be 'one-way' or 'two-way'"
fi
if [[ "$OVERWRITE" != "true" ]] && [[ "$OVERWRITE" != "false" ]]; then
  fail_input OVERWRITE_INVALID "overwrite must be 'true' or 'false'"
fi
if [[ "$STRICT" != "true" ]] && [[ "$STRICT" != "false" ]]; then
  echo "::error::strict must be 'true' or 'false'"; exit 1
fi
# An allowlist that is silently ignored would look like protection it does not provide.
if [[ "$STRICT" == "false" ]] && [[ -n "${INCLUDE_KEYS//[[:space:],]/}" ]]; then
  echo "::error::include-keys is only supported with strict=true"; exit 1
fi

exclude_patterns=()
# Parameter expansion rather than a process substitution: a failing subprocess there would silently leave the
# exclusions empty.
newline=$'\n'
while IFS= read -r pattern; do
  pattern="${pattern#"${pattern%%[![:space:]]*}"}"
  pattern="${pattern%"${pattern##*[![:space:]]}"}"
  if [[ -n "$pattern" ]]; then exclude_patterns+=("$pattern"); fi
done <<<"${EXCLUDE_KEYS//,/$newline}"

is_excluded() {
  local key="$1" pattern
  for pattern in ${exclude_patterns[@]+"${exclude_patterns[@]}"}; do
    # shellcheck disable=SC2053 # the unquoted right-hand side enables glob matching
    if [[ "$key" == $pattern ]]; then return 0; fi
  done
  return 1
}

# =====================================================================================================================
# Strict promotion (strict=true)
#
# Add-only promotion of an explicit allowlist (include-keys) of non-secret settings from the source environment to
# the target environment. Production is never a source: promotion always flows towards it. Invariants:
#   * Fail closed: any invalid input, lookup failure, malformed data or unpromotable key stops the step with a
#     non-zero status BEFORE anything is written, and no step output is produced. If the single write itself fails
#     or times out, the outcome is unknown (the CLI may have applied it, wholly or partly); that failure says so.
#   * Environments are resolved by exact name only (no sanitizing, no prefix matching).
#   * Writes only ever go to the target, only for keys absent from it, in a single Azure CLI call. Target entries
#     are never overwritten, including empty ones: existing key membership decides, not truthiness.
#   * Setting values are never printed. Tracing is off, Azure CLI and jq stderr are discarded, and failures report
#     only a phase, a stable code and the Azure CLI exit status. Only the allowlisted names (validated to a safe
#     character set) are echoed; an invalid include-keys entry is reported by position because it may be a pasted
#     NAME=value, and the raw list only ever travels on stdin.
#   * Settings data must be a single flat JSON object of strings (or nulls); anything else is malformed, so a
#     wrapped or nested response can never make an existing key look absent.
#   * Only allowlisted source values and the target's key names are kept after reading.
# =====================================================================================================================

STRICT_SETTING_NAME_RE='\A[A-Za-z0-9_][A-Za-z0-9_.:-]*\z'
STRICT_ENVIRONMENT_NAME_RE='\A[A-Za-z0-9][A-Za-z0-9._-]*\z'

# Classifies each approved key. Input: the source settings restricted to the approved keys. Output: "category<TAB>key".
# Source-side problems are errors whether or not the target already has the key; a key already in the target is
# otherwise skipped, so an empty source value only matters for a key that would be added.
STRICT_PLAN_JQ='
  . as $src
  | reduce $approved[] as $k (
      {missing: [], keyvault: [], empty: [], unwritable: [], casevariant: [], present: [], add: []};
      if ($src | has($k) | not) then .missing += [$k]
      else
        $src[$k] as $v
        | if $v != null and ($v | ascii_downcase | contains("@microsoft.keyvault(")) then .keyvault += [$k]
          elif any($target[]; . == $k) then .present += [$k]
          elif any($target[]; ascii_downcase == ($k | ascii_downcase)) then .casevariant += [$k]
          elif $v == null or ($v | test("\\A\\s*\\z")) then .empty += [$k]
          elif $v | explode | any(.[]; . == 0) then .unwritable += [$k]
          else .add += [$k]
          end
      end)
  | . as $plan
  | ("missing", "keyvault", "empty", "unwritable", "casevariant", "present", "add") as $c
  | $plan[$c][] | [$c, .] | @tsv'

strict_az() { az "$@" 2>/dev/null; }
strict_jq() { jq "$@" 2>/dev/null; }

strict_matches() { jq -en --arg v "$1" --arg re "$2" '$v | test($re)' >/dev/null 2>&1; }

# Sets APPROVED_JSON (sorted, de-duplicated JSON array), APPROVED_LINES (one name per line) and APPROVED_COUNT.
strict_parse_include_keys() {
  local entries bad rc=0
  entries=$(strict_jq -cRs \
    '[split("\n")[] | split(",")[] | sub("^\\s+"; "") | sub("\\s+$"; "") | select(length > 0)]' <<<"$INCLUDE_KEYS") || rc=$?
  if [[ $rc -ne 0 ]]; then strict_fail input INCLUDE_KEYS_UNPARSEABLE "include-keys could not be parsed" "$rc"; fi
  bad=$(strict_jq -r --arg re "$STRICT_SETTING_NAME_RE" \
    'to_entries[] | select(.value | test($re) | not) | .key + 1' <<<"$entries") || rc=$?
  if [[ $rc -ne 0 ]]; then strict_fail input INCLUDE_KEYS_UNPARSEABLE "include-keys could not be validated" "$rc"; fi
  if [[ -n "$bad" ]]; then
    strict_fail input INCLUDE_KEYS_INVALID \
      "include-keys entry number(s) $(tr '\n' ' ' <<<"$bad")are not exact setting names (no globs, '=' or whitespace)"
  fi
  APPROVED_JSON=$(strict_jq -c 'unique' <<<"$entries") || rc=$?
  APPROVED_LINES=$(strict_jq -r '.[]' <<<"$APPROVED_JSON") || rc=$?
  APPROVED_COUNT=$(strict_jq 'length' <<<"$APPROVED_JSON") || rc=$?
  if [[ $rc -ne 0 ]]; then strict_fail input INCLUDE_KEYS_UNPARSEABLE "include-keys could not be parsed" "$rc"; fi
  if [[ "$APPROVED_COUNT" -eq 0 ]]; then
    strict_fail input INCLUDE_KEYS_EMPTY "strict=true requires a non-empty include-keys allowlist"
  fi
}

strict_check_environment_input() {
  if [[ -z "$2" ]]; then strict_fail input ENVIRONMENT_EMPTY "$1 must be set explicitly in strict mode"; fi
  # Azure's own name for the production environment: it reaches production settings under another spelling, which
  # would bypass the production-only safeguards, so the one spelling "production" is the only accepted one. The
  # case-insensitive pattern keeps Bash 3.2 compatibility (no ${var,,}).
  case "$2" in
    [Dd][Ee][Ff][Aa][Uu][Ll][Tt])
      strict_fail input ENVIRONMENT_RESERVED "$1 must not be 'default' (Azure's name for the production environment); use 'production'" ;;
  esac
  if [[ "$2" != "production" ]] && ! strict_matches "$2" "$STRICT_ENVIRONMENT_NAME_RE"; then
    strict_fail input ENVIRONMENT_INVALID "$1 is not a valid exact environment name"
  fi
}

# Exact-name lookup: exactly one environment must carry the requested name ("production" needs no lookup). The listing
# is read unfiltered (a --query projection would drop null records and flatten nested lists) and must be well formed:
# an array of objects with a string name, so a record that cannot be interpreted is never skipped silently.
strict_require_environment() {
  local label="$1" requested="$2" raw count rc=0
  if [[ "$requested" == "production" ]]; then return 0; fi
  raw=$(strict_az staticwebapp environment list --name "$SWA_NAME" --resource-group "$RESOURCE_GROUP" -o json) || rc=$?
  if [[ $rc -ne 0 ]]; then strict_fail "resolve-$label" AZ_CLI_FAILED "could not list environments" "$rc"; fi
  count=$(strict_jq -rs --arg n "$requested" \
    'if length == 1 and (.[0] | type) == "array" and (.[0] | all(.[]; type == "object" and (.name | type) == "string"))
     then [.[0][] | select(.name == $n)] | length else error("malformed") end' <<<"$raw") || rc=$?
  if [[ $rc -ne 0 ]] || ! [[ "$count" =~ ^[0-9]+$ ]]; then
    strict_fail "resolve-$label" ENVIRONMENT_LIST_MALFORMED "the Azure CLI returned the environment list in an unexpected format"
  fi
  if [[ "$count" -eq 1 ]]; then return 0; fi
  # No listing of what exists: CLI output is never echoed, not even filtered.
  if [[ "$count" -eq 0 ]]; then
    strict_fail "resolve-$label" ENVIRONMENT_NOT_FOUND "no environment is named exactly '$requested'"
  fi
  strict_fail "resolve-$label" ENVIRONMENT_AMBIGUOUS "more than one environment is named exactly '$requested'"
}

# Values are decoded with base64 -d. A base64 where -d means something else (very old BSD/macOS: debug) would encode
# the value again and write it successfully, so prove the decoder before the first Azure CLI call.
strict_check_base64() {
  local decoded rc=0
  decoded=$(printf '%s' 'YWJj' | base64 -d 2>/dev/null && printf x) || rc=$?
  if [[ $rc -ne 0 ]] || [[ "$decoded" != "abcx" ]]; then
    strict_fail input BASE64_UNSUPPORTED "this runner's base64 does not decode with -d"
  fi
}

# strict_fetch_settings ENV PHASE JQ_TRANSFORM [JQ_ARGS...] -> sets FETCHED to the transformed settings object.
# The CLI output must be exactly one flat JSON object whose values are strings or nulls; anything else (including a
# wrapper such as {"properties": {...}}, which would make every real key look absent) is malformed. Only the
# transform's result is kept.
strict_fetch_settings() {
  local env_name="$1" phase="$2" transform="$3" raw rc=0
  shift 3
  local -a extra=()
  if [[ "$env_name" != "production" ]]; then extra=(--environment-name "$env_name"); fi
  raw=$(strict_az staticwebapp appsettings list --name "$SWA_NAME" --resource-group "$RESOURCE_GROUP" \
    ${extra[@]+"${extra[@]}"} --query "properties" -o json) || rc=$?
  if [[ $rc -ne 0 ]]; then strict_fail "$phase" AZ_CLI_FAILED "could not read settings" "$rc"; fi
  FETCHED=$(strict_jq -sc "$@" \
    "if length == 1 and (.[0] | type) == \"object\" and (.[0] | all(.[]; . == null or type == \"string\")) then .[0] | ($transform) else error(\"malformed\") end" \
    <<<"$raw") || rc=$?
  if [[ $rc -ne 0 ]] || [[ -z "$FETCHED" ]]; then
    strict_fail "$phase" SETTINGS_MALFORMED "the Azure CLI returned settings data in an unexpected format"
  fi
}

strict_main() {
  set +x
  local key category b64 value rc=0 error_count=0 add_count=0 plan_lines add_json add_lines source_json target_json
  local -a pairs=()

  # --- 1. Inputs: everything is validated before the first Azure CLI call. ---
  if [[ "$DIRECTION" != "one-way" ]]; then strict_fail input DIRECTION_INVALID "strict=true requires direction=one-way"; fi
  if [[ "$OVERWRITE" != "false" ]]; then strict_fail input OVERWRITE_INVALID "strict=true requires overwrite=false"; fi
  strict_check_environment_input source-environment "$SOURCE_ENVIRONMENT"
  strict_check_environment_input target-environment "$TARGET_ENVIRONMENT"
  if [[ "$SOURCE_ENVIRONMENT" == "production" ]]; then
    strict_fail input SOURCE_IS_PRODUCTION "production is never a strict source; settings are only promoted towards it"
  fi
  if [[ "$SOURCE_ENVIRONMENT" == "$TARGET_ENVIRONMENT" ]]; then
    strict_fail input ENVIRONMENT_SAME "source and target are the same environment"
  fi
  strict_parse_include_keys
  # Exclusions take precedence over the allowlist; a contradiction is an error, never a silent skip.
  while IFS= read -r key; do
    if is_excluded "$key"; then
      strict_fail input APPROVED_KEY_EXCLUDED "approved key '$key' also matches exclude-keys"
    fi
    if [[ "$TARGET_ENVIRONMENT" == "production" ]] && [[ "$key" == DEVELOPMENT_* ]]; then
      strict_fail input APPROVED_KEY_DEV_ONLY "approved key '$key' is DEVELOPMENT_-prefixed and never goes to production"
    fi
  done <<<"$APPROVED_LINES"
  strict_check_base64

  # --- 2. Environments, exact names only. ---
  strict_require_environment source-environment "$SOURCE_ENVIRONMENT"
  strict_require_environment target-environment "$TARGET_ENVIRONMENT"
  echo "Strict promotion: $SOURCE_ENVIRONMENT → $TARGET_ENVIRONMENT (add-only, $APPROVED_COUNT approved keys)"

  # --- 3. Reads. Only approved source entries and the target's key names are retained. ---
  strict_fetch_settings "$SOURCE_ENVIRONMENT" read-source \
    'with_entries(select(.key as $k | any($keys[]; . == $k)))' --argjson keys "$APPROVED_JSON"
  source_json="$FETCHED"
  strict_fetch_settings "$TARGET_ENVIRONMENT" read-target 'keys'
  target_json="$FETCHED"

  # --- 4. Plan and validate every approved key before any mutation. ---
  plan_lines=$(strict_jq -r --argjson approved "$APPROVED_JSON" --argjson target "$target_json" \
    "$STRICT_PLAN_JQ" <<<"$source_json") || rc=$?
  if [[ $rc -ne 0 ]]; then strict_fail plan PLAN_FAILED "could not evaluate the approved keys" "$rc"; fi
  add_json='[]'
  while IFS=$'\t' read -r category key; do
    case "$category" in
      present) echo "  SKIP (already in target, left unchanged): $key" ;;
      add) echo "  ADD: $key"; add_json=$(strict_jq -c --arg k "$key" '. + [$k]' <<<"$add_json") || rc=$? ;;
      missing) echo "  ERROR (approved key missing from source): $key"; error_count=$((error_count + 1)) ;;
      empty) echo "  ERROR (approved key is empty in source and absent from target): $key"; error_count=$((error_count + 1)) ;;
      keyvault) echo "  ERROR (source value is a Key Vault reference; secrets are managed manually): $key"; error_count=$((error_count + 1)) ;;
      unwritable) echo "  ERROR (source value contains a NUL character and cannot be written): $key"; error_count=$((error_count + 1)) ;;
      casevariant) echo "  ERROR (target has a key differing only by case; refusing to guess): $key"; error_count=$((error_count + 1)) ;;
    esac
  done <<<"$plan_lines"
  if [[ $rc -ne 0 ]]; then strict_fail plan PLAN_FAILED "could not evaluate the approved keys" "$rc"; fi
  if [[ $error_count -gt 0 ]]; then
    strict_fail plan APPROVED_KEYS_REJECTED "$error_count approved key(s) cannot be promoted"
  fi

  # --- 5. Single write to the target. ---
  add_lines=$(strict_jq -r --argjson add "$add_json" '. as $s | $add[] | [., ($s[.] | @base64)] | @tsv' <<<"$source_json") || rc=$?
  if [[ $rc -ne 0 ]]; then strict_fail plan PLAN_FAILED "could not read the values to promote" "$rc"; fi
  while IFS=$'\t' read -r key b64; do
    if [[ -z "$key" ]]; then continue; fi
    # The trailing x keeps trailing newlines, which command substitution would otherwise strip.
    value=$(printf '%s' "$b64" | base64 -d && printf x) || rc=$?
    if [[ $rc -ne 0 ]]; then strict_fail plan PLAN_FAILED "could not decode a value to promote" "$rc"; fi
    pairs+=("$key=${value%x}")
    add_count=$((add_count + 1))
  done <<<"$add_lines"

  if [[ $add_count -gt 0 ]]; then
    local -a extra=()
    if [[ "$TARGET_ENVIRONMENT" != "production" ]]; then extra=(--environment-name "$TARGET_ENVIRONMENT"); fi
    strict_az staticwebapp appsettings set --name "$SWA_NAME" --resource-group "$RESOURCE_GROUP" \
      ${extra[@]+"${extra[@]}"} --setting-names "${pairs[@]}" >/dev/null || rc=$?
    if [[ $rc -ne 0 ]]; then
      # The CLI may have applied the change (in whole or in part) before it failed or timed out.
      strict_fail write AZ_CLI_FAILED "the write to the target failed or timed out, so it may have been applied in whole or in part; inspect the target's settings before running again" "$rc"
    fi
  fi

  if [[ $add_count -gt 0 ]]; then write_outputs true "$add_count" 0; else write_outputs false 0 0; fi
  echo ""
  echo "=== Summary ==="
  echo "Source → Target: $add_count"
  echo "Target → Source: 0"
  echo "Total synced: $add_count"
}

if [[ "$STRICT" == "true" ]]; then
  strict_main
  exit 0
fi

# =====================================================================================================================
# Legacy sync (strict=false) — unchanged behaviour.
# =====================================================================================================================

# Prints the SWA environment name for a requested environment: an exact name, the sanitized branch name,
# or (only when exactly one environment qualifies) a longer name starting with it, or a name truncated
# from it to at least MIN_TRUNCATED characters (SWA limits preview names; 16 is the usual length).
# Returns 1 if none exists and 3 if more than one environment qualifies.
resolve_env() {
  local requested="$1" names sanitized matches count
  if [[ -z "$requested" ]] || [[ "$requested" == "production" ]]; then
    echo "production"
    return 0
  fi
  names=$(az staticwebapp environment list --name "$SWA_NAME" --resource-group "$RESOURCE_GROUP" --query "[].name" -o tsv) || return 2
  if grep -qxF -- "$requested" <<<"$names"; then echo "$requested"; return 0; fi
  sanitized=$(sed 's/[^a-zA-Z0-9]//g' <<<"$requested" | tr '[:upper:]' '[:lower:]')
  if [[ -z "$sanitized" ]]; then return 1; fi
  if grep -qxF -- "$sanitized" <<<"$names"; then echo "$sanitized"; return 0; fi
  # Fall back to prefix matches in either direction, but only when exactly one environment qualifies.
  matches=$(awk -v p="$sanitized" -v min="$MIN_TRUNCATED" \
    'NF && (index($0, p) == 1 || (length($0) >= min && index(p, $0) == 1))' <<<"$names")
  count=$(grep -c . <<<"$matches" || true)
  if [[ "$count" -eq 1 ]]; then echo "$matches"; return 0; fi
  if [[ "$count" -gt 1 ]]; then
    echo "::error::'$requested' matches more than one environment: $(tr '\n' ' ' <<<"$matches")" >&2
    return 3
  fi
  return 1
}

list_environments() {
  az staticwebapp environment list --name "$SWA_NAME" --resource-group "$RESOURCE_GROUP" --query "[].name" -o tsv || true
}

set +e
target_env=$(resolve_env "$TARGET_ENVIRONMENT"); target_rc=$?
set -e
if [[ $target_rc -eq 1 ]]; then
  echo "::warning::Could not find target environment matching: $TARGET_ENVIRONMENT"
  echo "Available environments:"
  list_environments
  write_outputs false 0 0
  exit 0
elif [[ $target_rc -ne 0 ]]; then
  echo "::error::Could not look up the target environment '$TARGET_ENVIRONMENT'"
  exit 1
fi

set +e
source_env=$(resolve_env "$SOURCE_ENVIRONMENT"); source_rc=$?
set -e
if [[ $source_rc -ne 0 ]]; then
  echo "::error::Could not find source environment matching: $SOURCE_ENVIRONMENT"
  echo "Available environments:"
  list_environments
  exit 1
fi

if [[ "$source_env" == "$target_env" ]]; then
  echo "::error::Source and target resolve to the same environment ($source_env)"
  exit 1
fi

echo "Syncing settings: $source_env → $target_env (direction=$DIRECTION, overwrite=$OVERWRITE)"
if [[ ${#exclude_patterns[@]} -gt 0 ]]; then echo "Excluded keys: ${exclude_patterns[*]}"; fi

get_settings() {
  local -a extra=()
  if [[ "$1" != "production" ]]; then extra=(--environment-name "$1"); fi
  az staticwebapp appsettings list --name "$SWA_NAME" --resource-group "$RESOURCE_GROUP" ${extra[@]+"${extra[@]}"} \
    --query "properties" -o json | jq -c '. // {}'
}

set_settings() {
  local env_name="$1"; shift
  local -a extra=()
  if [[ "$env_name" != "production" ]]; then extra=(--environment-name "$env_name"); fi
  az staticwebapp appsettings set --name "$SWA_NAME" --resource-group "$RESOURCE_GROUP" ${extra[@]+"${extra[@]}"} \
    --setting-names "$@" > /dev/null
}

# sync_direction FROM_SETTINGS TO_ENV TO_SETTINGS -> prints the number of settings written
sync_direction() {
  local from_settings="$1" to_env="$2" to_settings="$3"
  local encoded key value existing has_key
  local -a pairs=()
  while IFS= read -r encoded; do
    [[ -z "$encoded" ]] && continue
    key=$(base64 -d <<<"$encoded" | jq -r '.key') || return 1
    value=$(base64 -d <<<"$encoded" | jq -r '.value // empty') || return 1
    [[ -z "$value" ]] && continue

    if is_excluded "$key"; then
      echo "  SKIP (excluded): $key" >&2
      continue
    fi
    if [[ "$to_env" == "production" ]] && [[ "$key" == DEVELOPMENT_* ]]; then
      echo "  SKIP (dev-only): $key" >&2
      continue
    fi
    # Key Vault references resolve only in the production environment.
    if [[ "$to_env" != "production" ]] && [[ "$value" == @Microsoft.KeyVault\(* ]]; then
      echo "  SKIP (Key Vault reference, production only): $key" >&2
      continue
    fi

    has_key=$(jq --arg k "$key" 'has($k)' <<<"$to_settings") || return 1
    existing=$(jq -r --arg k "$key" '.[$k] // empty' <<<"$to_settings") || return 1
    if [[ "$has_key" != "true" ]] || [[ -z "$existing" ]]; then
      echo "  ADD: $key" >&2
      pairs+=("$key=$value")
    elif [[ "$OVERWRITE" == "true" ]] && [[ "$existing" != "$value" ]]; then
      echo "  UPDATE: $key" >&2
      pairs+=("$key=$value")
    fi
  done < <(jq -r 'to_entries[] | @base64' <<<"$from_settings")

  if [[ ${#pairs[@]} -gt 0 ]]; then
    set_settings "$to_env" "${pairs[@]}" || return 1
  fi
  echo "${#pairs[@]}"
}

echo "Fetching settings from $source_env..."
source_settings=$(get_settings "$source_env")
echo "Fetching settings from $target_env..."
target_settings=$(get_settings "$target_env")
echo "Source ($source_env): $(jq -r 'keys | length' <<<"$source_settings") settings"
echo "Target ($target_env): $(jq -r 'keys | length' <<<"$target_settings") settings"

echo ""
echo "=== Syncing $source_env → $target_env ==="
source_to_target=$(sync_direction "$source_settings" "$target_env" "$target_settings")
echo "Synced $source_to_target settings to $target_env"

target_to_source=0
if [[ "$DIRECTION" == "two-way" ]]; then
  echo ""
  echo "=== Syncing $target_env → $source_env ==="
  target_to_source=$(sync_direction "$target_settings" "$source_env" "$source_settings")
  echo "Synced $target_to_source settings to $source_env"
fi

total=$((source_to_target + target_to_source))
if [[ $total -gt 0 ]]; then
  write_outputs true "$source_to_target" "$target_to_source"
else
  write_outputs false "$source_to_target" "$target_to_source"
fi

echo ""
echo "=== Summary ==="
echo "Source → Target: $source_to_target"
echo "Target → Source: $target_to_source"
echo "Total synced: $total"
