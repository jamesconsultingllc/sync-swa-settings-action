#!/usr/bin/env bash
# Offline tests for scripts/sync-settings.sh. They run the real script (the one action.yml invokes) against a mock
# Azure CLI (tests/mock-bin/az), so nothing here can reach Azure, and every value is synthetic.
#
# Usage: bash tests/run-tests.sh      (needs bash and jq; exits non-zero if any case fails)
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/sync-settings.sh"
MOCK_BIN="$ROOT/tests/mock-bin"
MOCK_JQ_BIN="$ROOT/tests/mock-jq"
MOCK_BASE64_BIN="$ROOT/tests/mock-base64"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if ! command -v jq >/dev/null 2>&1; then echo "jq is required to run the tests"; exit 2; fi
# Guard against ever reaching a real Azure CLI: the mock must win the PATH lookup used for every run.
if [[ "$(PATH="$MOCK_BIN:$PATH" type -P az)" != "$MOCK_BIN/az" ]]; then
  echo "the mock az is not first on PATH; refusing to run"; exit 2
fi

CASES=0; PASSED=0; FAILED=0; CASE_FAILED=0; CASE_NAME=""; CASE_DIR=""; RC=0

# ---------- case plumbing ----------

begin() {
  CASE_NAME="$1"; CASES=$((CASES + 1)); CASE_FAILED=0
  CASE_DIR="$WORK/case-$CASES"
  mkdir -p "$CASE_DIR/state/settings" "$CASE_DIR/state/fail" "$CASE_DIR/azure-config"
  IN_STRICT=true; IN_SOURCE=develop; IN_TARGET=production; IN_DIRECTION=one-way; IN_OVERWRITE=false
  IN_EXCLUDE=""; IN_INCLUDE="APP_MODE, API_BASE_URL, FEATURE_FLAG, EXISTING_EMPTY"
  IN_JQ_FAIL=""; IN_XTRACE=""; IN_SWA_NAME="swa-test"; IN_BASE64_BAD=""; IN_SHOPT=""
}

bad() { CASE_FAILED=1; echo "    x $CASE_NAME: $*"; }

end() {
  if grep -q '^UNEXPECTED' "$CASE_DIR/state/calls.log" 2>/dev/null; then bad "the mock saw an unexpected az invocation"; fi
  if [[ $CASE_FAILED -eq 0 ]]; then
    PASSED=$((PASSED + 1)); echo "  ok  $CASE_NAME"
  else
    FAILED=$((FAILED + 1)); echo "  FAIL $CASE_NAME"
    echo "    --- calls ---"; sed 's/^/    /' "$CASE_DIR/state/calls.log" 2>/dev/null
    echo "    --- output (synthetic data only) ---"; sed 's/^/    /' "$CASE_DIR/stdout" "$CASE_DIR/stderr" 2>/dev/null
  fi
}

environments() { printf '%s\n' "$@" > "$CASE_DIR/state/environments"; }
settings() { printf '%s\n' "$2" > "$CASE_DIR/state/settings/$1.json"; }
fail_op() { printf '%s\n' "$2" > "$CASE_DIR/state/fail/$1"; }

default_fixture() {
  environments develop featurelongprevi
  settings develop '{"APP_MODE":"synthetic-dev-mode","API_BASE_URL":"synthetic-dev-url","FEATURE_FLAG":"synthetic-dev-flag","EXISTING_EMPTY":"synthetic-dev-fill","SECRET_TOKEN":"synthetic-dev-secret","DEVELOPMENT_DEBUG":"synthetic-dev-debug"}'
  settings production '{"FEATURE_FLAG":"synthetic-prod-flag","EXISTING_EMPTY":"","SECRET_TOKEN":"synthetic-prod-secret"}'
}

run() {
  rm -rf "$CASE_DIR/before"; cp -R "$CASE_DIR/state/settings" "$CASE_DIR/before"
  : > "$CASE_DIR/github_output"; : > "$CASE_DIR/state/calls.log"
  local -a opt=() shopt_opt=()
  local path="$MOCK_BIN:$PATH"
  if [[ "$IN_STRICT" != "absent" ]]; then opt=("STRICT=$IN_STRICT" "INCLUDE_KEYS=$IN_INCLUDE"); fi
  if [[ -n "$IN_JQ_FAIL" ]]; then opt+=("MOCK_JQ_FAIL_ON=$IN_JQ_FAIL"); path="$MOCK_JQ_BIN:$path"; fi
  if [[ -n "$IN_BASE64_BAD" ]]; then path="$MOCK_BASE64_BIN:$path"; fi
  if [[ -n "$IN_XTRACE" ]]; then opt+=("SHELLOPTS=xtrace"); fi
  # bash -O enables the shell option before the script runs, like an inherited BASHOPTS, on Bash 3.2 as well.
  if [[ -n "$IN_SHOPT" ]]; then shopt_opt=(-O "$IN_SHOPT"); fi
  env PATH="$path" MOCK_AZ_STATE="$CASE_DIR/state" AZURE_CONFIG_DIR="$CASE_DIR/azure-config" \
    GITHUB_OUTPUT="$CASE_DIR/github_output" SWA_NAME="$IN_SWA_NAME" RESOURCE_GROUP=rg-test \
    SOURCE_ENVIRONMENT="$IN_SOURCE" TARGET_ENVIRONMENT="$IN_TARGET" DIRECTION="$IN_DIRECTION" \
    OVERWRITE="$IN_OVERWRITE" EXCLUDE_KEYS="$IN_EXCLUDE" MIN_TRUNCATED=16 ${opt[@]+"${opt[@]}"} \
    bash ${shopt_opt[@]+"${shopt_opt[@]}"} "$SCRIPT" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"
  RC=$?
}

# ---------- assertions ----------

calls() { cat "$CASE_DIR/state/calls.log"; }
all_output() { cat "$CASE_DIR/stdout" "$CASE_DIR/stderr"; }

expect_rc() { if [[ "$RC" -ne "$1" ]]; then bad "exit status $RC, expected $1"; fi; }
expect_failed() { if [[ "$RC" -eq 0 ]]; then bad "expected a non-zero exit status"; fi; }
expect_calls() {
  local want; want="$(printf '%s\n' "$@")"
  if [[ "$(calls)" != "$want" ]]; then bad "calls were [$(calls | tr '\n' '|')], expected [$(tr '\n' '|' <<<"$want")]"; fi
}
expect_no_calls() { if [[ -s "$CASE_DIR/state/calls.log" ]]; then bad "unexpected az calls: $(calls | tr '\n' '|')"; fi; }
expect_no_writes() { if grep -q '^SET' "$CASE_DIR/state/calls.log"; then bad "settings were written"; fi; }
expect_has() { if ! all_output | grep -qF -- "$1"; then bad "output lacks: $1"; fi; }
expect_lacks() { if all_output | grep -qF -- "$1"; then bad "output must not contain: $1"; fi; }
expect_no_leak() { if all_output | grep -q 'synthetic-'; then bad "a synthetic value or az output leaked into the log"; fi; }
expect_outputs() {
  local want; want="$(printf 'synced=%s\nsource_to_target=%s\ntarget_to_source=%s\n' "$1" "$2" "$3")"
  if [[ "$(cat "$CASE_DIR/github_output")" != "${want%$'\n'}" ]]; then bad "step outputs were [$(tr '\n' ' ' < "$CASE_DIR/github_output")]"; fi
}
expect_no_outputs() { if [[ -s "$CASE_DIR/github_output" ]]; then bad "step outputs were written on failure"; fi; }
expect_settings() {
  if [[ "$(jq -S . "$CASE_DIR/state/settings/$1.json")" != "$(jq -S . <<<"$2")" ]]; then
    bad "settings of $1 are [$(jq -cS . "$CASE_DIR/state/settings/$1.json")]"
  fi
}
expect_unchanged() { if ! diff -r "$CASE_DIR/before" "$CASE_DIR/state/settings" >/dev/null; then bad "settings changed"; fi; }

# A strict run that must stop: non-zero, the given code, nothing written, no outputs, nothing leaked.
expect_rejected() {
  expect_failed; expect_has "code=$1"; expect_has "nothing was written"; expect_no_writes; expect_no_outputs; expect_no_leak; expect_unchanged
}
# Same, for input problems that must be caught before any Azure CLI call.
expect_rejected_before_azure() { expect_rejected "$1"; expect_no_calls; }

# ---------- strict mode ----------

begin "strict adds only absent approved keys and leaves every target entry alone"
default_fixture; run
expect_rc 0
expect_calls "LIST_ENV" "READ develop" "READ production" "SET production API_BASE_URL,APP_MODE"
expect_outputs true 2 0
expect_settings production '{"FEATURE_FLAG":"synthetic-prod-flag","EXISTING_EMPTY":"","SECRET_TOKEN":"synthetic-prod-secret","APP_MODE":"synthetic-dev-mode","API_BASE_URL":"synthetic-dev-url"}'
expect_has "ADD: API_BASE_URL"; expect_has "SKIP (already in target, left unchanged): FEATURE_FLAG"
expect_has "SKIP (already in target, left unchanged): EXISTING_EMPTY"
expect_no_leak
if ! cmp -s "$CASE_DIR/before/develop.json" "$CASE_DIR/state/settings/develop.json"; then bad "source settings changed"; fi
end

begin "strict writes nothing and reports synced=false when every approved key already exists"
default_fixture
settings production '{"APP_MODE":"synthetic-prod-mode","API_BASE_URL":"","FEATURE_FLAG":"synthetic-prod-flag","EXISTING_EMPTY":""}'
run
expect_rc 0; expect_calls "LIST_ENV" "READ develop" "READ production"; expect_outputs false 0 0; expect_unchanged; expect_no_leak
end

begin "strict copies values exactly"
default_fixture
IN_INCLUDE="SPECIAL_VALUE, TRAILING_NEWLINE, DASH_VALUE"
settings develop '{"SPECIAL_VALUE":"  synthetic with spaces = and \"quotes\" $HOME `date` \\ back\\slash","TRAILING_NEWLINE":"synthetic-line\n","DASH_VALUE":"--synthetic-dash"}'
run
expect_rc 0
expect_settings production '{"FEATURE_FLAG":"synthetic-prod-flag","EXISTING_EMPTY":"","SECRET_TOKEN":"synthetic-prod-secret","SPECIAL_VALUE":"  synthetic with spaces = and \"quotes\" $HOME `date` \\ back\\slash","TRAILING_NEWLINE":"synthetic-line\n","DASH_VALUE":"--synthetic-dash"}'
end

begin "strict parses the allowlist: separators, whitespace, CRLF, duplicates and blank entries"
default_fixture
IN_INCLUDE=$' APP_MODE ,\r\n API_BASE_URL,,\n\n  APP_MODE,\r\n'
run
expect_rc 0; expect_calls "LIST_ENV" "READ develop" "READ production" "SET production API_BASE_URL,APP_MODE"
end

begin "strict resolves exact environment names, not fuzzy matches (prefix of a longer slot)"
default_fixture; environments developer develop-2 featurelongprevi; run
expect_rejected ENVIRONMENT_NOT_FOUND; expect_calls "LIST_ENV"; expect_lacks "developer"; expect_lacks "Available environments"; expect_lacks "::warning::"
end

begin "strict does not fall back to the sanitized or truncated slot name"
default_fixture; IN_SOURCE=featurelongpreviewbranch; run
expect_rejected ENVIRONMENT_NOT_FOUND; expect_calls "LIST_ENV"
end

begin "strict environment lookup is case sensitive"
default_fixture; IN_SOURCE=Develop; run
expect_rejected ENVIRONMENT_NOT_FOUND
end

begin "strict fails on an ambiguous environment name"
default_fixture; environments develop develop; run
expect_rejected ENVIRONMENT_AMBIGUOUS
end

begin "strict fails, rather than warns and succeeds, when the target slot is missing"
default_fixture; IN_TARGET=nosuchslot; run
expect_rejected ENVIRONMENT_NOT_FOUND; expect_calls "LIST_ENV" "LIST_ENV"; expect_lacks "::warning::"
end

begin "strict accepts an environment list printed with CRLF line endings in the JSON"
default_fixture; printf '[{"name":"develop"},\r\n{"name":"featurelongprevi"}]\r\n' > "$CASE_DIR/state/environments.json"; run
expect_rc 0
end

# An unparseable listing, or one with a record that has no usable name, must never be skipped over.
for variant in 'not json synthetic-garbage' '' '{}' 'null' '"synthetic-string"' '[] []' '["develop"]' '[{"name":"develop"},{"id":"synthetic-nameless"}]' \
  '[{"name":"develop"},{"name":null}]' '[{"name":"develop"},{"name":7}]' '[{"name":"develop"},null]' '[{"name":"develop"},[{"name":"nested"}]]' \
  '{"value":[{"name":"develop"}]}'; do
  begin "strict rejects a malformed environment list: ${variant:-<empty>}"
  default_fixture; printf '%s\n' "$variant" > "$CASE_DIR/state/environments.json"; run
  expect_rejected ENVIRONMENT_LIST_MALFORMED; expect_has "phase=resolve-source-environment"; expect_calls "LIST_ENV"
  end
done

begin "strict rejects production as source even when the target is production too"
default_fixture; IN_SOURCE=production; run
expect_rejected_before_azure SOURCE_IS_PRODUCTION
end

begin "strict fails when source and target are the same slot"
default_fixture; IN_TARGET=develop; run
expect_rejected_before_azure ENVIRONMENT_SAME
end

begin "strict never uses production as the source, so settings cannot flow from production back to develop"
default_fixture; IN_SOURCE=production; IN_TARGET=develop; IN_INCLUDE="SECRET_TOKEN"; run
expect_rejected_before_azure SOURCE_IS_PRODUCTION
end

begin "strict can promote between non-production environments (one-way, no reverse writes)"
default_fixture; IN_SOURCE=develop; IN_TARGET=featurelongprevi; IN_INCLUDE="APP_MODE"
settings featurelongprevi '{"OTHER":"synthetic-x"}'; run
expect_rc 0; expect_calls "LIST_ENV" "LIST_ENV" "READ develop" "READ featurelongprevi" "SET featurelongprevi APP_MODE"; expect_no_leak
end

begin "strict allows DEVELOPMENT_ keys outside production"
default_fixture; IN_TARGET=featurelongprevi; IN_INCLUDE="DEVELOPMENT_DEBUG"
settings featurelongprevi '{}'; run
expect_rc 0; expect_calls "LIST_ENV" "LIST_ENV" "READ develop" "READ featurelongprevi" "SET featurelongprevi DEVELOPMENT_DEBUG"
end

# invalid inputs: no Azure CLI call at all
strict_invalid() { # $1 = expected error code; the caller has already adjusted IN_*
  default_fixture; run; expect_rejected_before_azure "$1"
}
begin "strict requires a non-empty allowlist (empty)"; IN_INCLUDE=""; strict_invalid INCLUDE_KEYS_EMPTY; end
begin "strict requires a non-empty allowlist (only separators and whitespace)"; IN_INCLUDE=$' , \n ,,\n'; strict_invalid INCLUDE_KEYS_EMPTY; end
begin "strict rejects glob patterns in the allowlist"; IN_INCLUDE="APP_*"; strict_invalid INCLUDE_KEYS_INVALID; end
begin "strict rejects ? and [] in the allowlist"; IN_INCLUDE="APP_MODE?"; strict_invalid INCLUDE_KEYS_INVALID; end
begin "strict rejects internal whitespace in the allowlist"; IN_INCLUDE="APP MODE"; strict_invalid INCLUDE_KEYS_INVALID; end
begin "strict rejects a leading dash in the allowlist"; IN_INCLUDE="-APP_MODE"; strict_invalid INCLUDE_KEYS_INVALID; end
begin "strict rejects NAME=value in the allowlist without echoing the value"
IN_INCLUDE=$'APP_MODE\nAPI_KEY=synthetic-pasted-secret'; strict_invalid INCLUDE_KEYS_INVALID; expect_has "entry number(s) 2"
end
begin "strict requires direction one-way"; IN_DIRECTION=two-way; strict_invalid DIRECTION_INVALID; end
begin "strict requires overwrite false"; IN_OVERWRITE=true; strict_invalid OVERWRITE_INVALID; end
begin "strict rejects an empty source environment"; IN_SOURCE=""; strict_invalid ENVIRONMENT_EMPTY; end
begin "strict rejects an empty target environment"; IN_TARGET=""; strict_invalid ENVIRONMENT_EMPTY; end
begin "strict rejects an unsafe environment name"; IN_SOURCE="dev elop"; strict_invalid ENVIRONMENT_INVALID; end
begin "strict rejects a multi-line environment name"; IN_SOURCE=$'develop\nfeaturelongprevi'; strict_invalid ENVIRONMENT_INVALID; end

# "default" is Azure's name for the production environment; it must never act as an alias that sidesteps the
# production-only safeguards, even when the environment listing contains it.
reserved_default() { # $1 = source name, $2 = target name, $3 = allowlist; the listing and settings include "default"
  IN_SOURCE="$1"; IN_TARGET="$2"; IN_INCLUDE="$3"
  default_fixture; environments develop default Default; settings default '{"APP_MODE":"synthetic-default-mode"}'; run
  expect_rejected_before_azure ENVIRONMENT_RESERVED
}
for spelling in default Default DEFAULT dEfAuLt; do
  begin "strict rejects '$spelling' as the source environment (it would bypass SOURCE_IS_PRODUCTION)"
  reserved_default "$spelling" production "APP_MODE"
  end
  begin "strict rejects '$spelling' as the target environment (it would bypass the DEVELOPMENT_ production safeguard)"
  reserved_default develop "$spelling" "APP_MODE, DEVELOPMENT_DEBUG"
  end
done
begin "strict rejects default as source and target alike, without reading or writing"
reserved_default default default "APP_MODE"
end
begin "strict still accepts slot names that merely contain the word default"
default_fixture; environments develop default-preview predefault; IN_TARGET=default-preview; IN_INCLUDE="APP_MODE"
settings default-preview '{}'; run
expect_rc 0; expect_calls "LIST_ENV" "LIST_ENV" "READ develop" "READ default-preview" "SET default-preview APP_MODE"
end

# An inherited nocasematch must not turn "Production" into an alias of the production slot.
for spelling in Production PRODUCTION; do
  begin "strict compares environment names case-sensitively even with nocasematch set: target $spelling"
  default_fixture; IN_SHOPT=nocasematch; IN_TARGET="$spelling"; run
  expect_rejected ENVIRONMENT_NOT_FOUND; expect_calls "LIST_ENV" "LIST_ENV"
  end
  begin "strict compares environment names case-sensitively even with nocasematch set: source $spelling"
  default_fixture; IN_SHOPT=nocasematch; IN_SOURCE="$spelling"; run
  expect_rejected ENVIRONMENT_NOT_FOUND; expect_calls "LIST_ENV"
  end
done
begin "strict never promotes an approved DEVELOPMENT_ key to production"; IN_INCLUDE="APP_MODE, DEVELOPMENT_DEBUG"; strict_invalid APPROVED_KEY_DEV_ONLY; end
begin "strict lets exclude-keys win over the allowlist, as an error"; IN_EXCLUDE="API_*"; strict_invalid APPROVED_KEY_EXCLUDED; end

begin "an invalid strict value fails before any Azure CLI call"
IN_STRICT=yes; default_fixture; run
expect_failed; expect_no_calls; expect_no_outputs; expect_has "strict must be"
end
for spelling in FALSE False TRUE True; do
  begin "strict=$spelling is rejected even with nocasematch set, never read as false or true"
  IN_STRICT="$spelling"; IN_SHOPT=nocasematch; default_fixture; run
  expect_failed; expect_no_calls; expect_no_outputs; expect_has "strict must be"
  end
done

begin "strict rejects a missing approved key in the source and writes nothing, even for other keys"
default_fixture; IN_INCLUDE="APP_MODE, NOT_IN_SOURCE"; run
expect_rejected APPROVED_KEYS_REJECTED; expect_has "ERROR (approved key missing from source): NOT_IN_SOURCE"
end

begin "strict rejects a source-missing key even when the target already has it"
default_fixture; IN_INCLUDE="APP_MODE, GHOST"
settings production '{"GHOST":"synthetic-only-in-prod"}'; run
expect_rejected APPROVED_KEYS_REJECTED; expect_has "GHOST"
end

empty_source_value() { # raw JSON value for EMPTY_IN_SOURCE
  default_fixture; IN_INCLUDE="APP_MODE, EMPTY_IN_SOURCE"
  settings develop "{\"APP_MODE\":\"synthetic-dev-mode\",\"EMPTY_IN_SOURCE\":$1}"; run
  expect_rejected APPROVED_KEYS_REJECTED; expect_has "EMPTY_IN_SOURCE"
}
begin "strict stops on an empty source value that would be added"; empty_source_value '""'; end
begin "strict stops on a whitespace-only source value that would be added"; empty_source_value '"  \t "'; end
begin "strict stops on a null source value that would be added"; empty_source_value 'null'; end

begin "strict stops on a source value containing a NUL character, which cannot be written faithfully"
default_fixture; IN_INCLUDE="APP_MODE, NUL_VALUE"
settings develop '{"APP_MODE":"synthetic-dev-mode","NUL_VALUE":"synthetic-a\u0000b"}'; run
expect_rejected APPROVED_KEYS_REJECTED; expect_has "NUL_VALUE"; expect_has "NUL character"
end

begin "strict leaves a key alone when its source value is empty but the target already has it"
default_fixture; IN_INCLUDE="APP_MODE, EMPTY_IN_SOURCE"
settings develop '{"APP_MODE":"synthetic-dev-mode","EMPTY_IN_SOURCE":""}'
settings production '{"EMPTY_IN_SOURCE":"synthetic-prod-value"}'; run
expect_rc 0; expect_calls "LIST_ENV" "READ develop" "READ production" "SET production APP_MODE"
expect_settings production '{"EMPTY_IN_SOURCE":"synthetic-prod-value","APP_MODE":"synthetic-dev-mode"}'
end

keyvault_value() { # source value; optional target settings
  default_fixture; IN_INCLUDE="APP_MODE, VAULT_BACKED"
  settings develop "{\"APP_MODE\":\"synthetic-dev-mode\",\"VAULT_BACKED\":\"$1\"}"
  if [[ -n "${2:-}" ]]; then settings production "$2"; fi
  run
  expect_rejected APPROVED_KEYS_REJECTED; expect_has "Key Vault reference"; expect_lacks "synthetic.invalid"
}
begin "strict rejects a Key Vault reference"
keyvault_value '@Microsoft.KeyVault(SecretUri=https://synthetic.invalid/secrets/synthetic-ref)'; end
begin "strict rejects a Key Vault reference regardless of case"
keyvault_value '@microsoft.KEYVAULT(SecretUri=https://synthetic.invalid/secrets/synthetic-ref)'; end
begin "strict rejects a value with an embedded Key Vault reference"
keyvault_value 'prefix @Microsoft.KeyVault(SecretUri=https://synthetic.invalid/secrets/synthetic-ref)'; end
begin "strict rejects a Key Vault reference even when the target already has the key"
keyvault_value '@Microsoft.KeyVault(SecretUri=https://synthetic.invalid/secrets/synthetic-ref)' '{"VAULT_BACKED":"synthetic-prod-value"}'; end

begin "strict refuses a target key that differs only by case"
default_fixture; IN_INCLUDE="APP_MODE"; settings production '{"app_mode":"synthetic-prod-mode"}'; run
expect_rejected APPROVED_KEYS_REJECTED; expect_has "differing only by case"
end

malformed() { # which environment's read is malformed, raw content
  default_fixture; settings "$1" "$2"; run
  expect_rejected SETTINGS_MALFORMED
}
# The wrapped and non-flat variants matter most: {"properties": {...}} would otherwise make every real target key
# look absent and let a present key be "added" (overwritten by the CLI's read-modify-write).
for variant in 'not json synthetic-garbage' '[]' 'null' '"synthetic-string"' '' '{"APP_MODE":"synthetic-a"} {"B":"synthetic-b"}' '{"APP_MODE":"synthetic-truncated' \
  '{"properties":{"APP_MODE":"synthetic-wrapped"}}' '{"APP_MODE":123}' '{"APP_MODE":true}' '{"APP_MODE":["synthetic-a"]}'; do
  begin "strict rejects malformed source settings data: ${variant:-<empty>}"; malformed develop "$variant"; expect_has "phase=read-source"; end
  begin "strict rejects malformed target settings data: ${variant:-<empty>}"; malformed production "$variant"; expect_has "phase=read-target"; end
done

begin "strict reports an environment listing failure without leaking CLI output"
default_fixture; fail_op list-env 7; run
expect_rejected AZ_CLI_FAILED; expect_has "exit-status=7"; expect_has "phase=resolve-source-environment"; expect_calls "LIST_ENV"
end
begin "strict reports a source read failure without leaking CLI output"
default_fixture; fail_op list-settings.develop 4; run
expect_rejected AZ_CLI_FAILED; expect_has "phase=read-source"; expect_has "exit-status=4"
end
begin "strict reports a target read failure without leaking CLI output"
default_fixture; fail_op list-settings.production 5; run
expect_rejected AZ_CLI_FAILED; expect_has "phase=read-target"; expect_has "exit-status=5"
end
begin "strict reports a write failure as an unknown outcome: no success outputs, no leak, no 'nothing was written'"
default_fixture; fail_op set 9; run
expect_failed; expect_has "code=AZ_CLI_FAILED"; expect_has "phase=write"; expect_has "exit-status=9"
expect_has "may have been applied"; expect_has "inspect the target"; expect_lacks "nothing was written"; expect_lacks "retry"
expect_no_outputs; expect_no_leak; expect_unchanged
expect_calls "LIST_ENV" "READ develop" "READ production" "SET production API_BASE_URL,APP_MODE"
end
begin "strict reports a write that was applied and then failed as an unknown outcome, never as unchanged"
default_fixture; printf '%s\n%s\n' 9 apply > "$CASE_DIR/state/fail/set"; run
expect_failed; expect_has "code=AZ_CLI_FAILED"; expect_has "phase=write"; expect_has "exit-status=9"
expect_has "may have been applied"; expect_has "inspect the target"; expect_lacks "nothing was written"; expect_lacks "retry"
expect_no_outputs; expect_no_leak
expect_settings production '{"FEATURE_FLAG":"synthetic-prod-flag","EXISTING_EMPTY":"","SECRET_TOKEN":"synthetic-prod-secret","API_BASE_URL":"synthetic-dev-url","APP_MODE":"synthetic-dev-mode"}'
expect_calls "LIST_ENV" "READ develop" "READ production" "SET production API_BASE_URL,APP_MODE"
end

begin "strict stops before any Azure call when base64 -d does not decode on the runner"
default_fixture; IN_BASE64_BAD=1; run
expect_rejected_before_azure BASE64_UNSUPPORTED
end

# Every jq program of the strict path must propagate failure (inside $(...), pipelines and here-strings alike);
# each fragment below identifies one program, and the mock jq fails it while printing synthetic output.
jq_failure() { # $1 = fragment of the jq program to break, $2 = expected error code
  begin "strict stops, writing nothing, when jq fails in: $1"
  default_fixture; IN_JQ_FAIL="$1"; run
  expect_rejected "$2"
  end
}
jq_failure 'split("\n")' INCLUDE_KEYS_UNPARSEABLE
jq_failure 'test($re) | not' INCLUDE_KEYS_UNPARSEABLE
jq_failure 'unique' INCLUDE_KEYS_UNPARSEABLE
jq_failure '$v | test($re)' ENVIRONMENT_INVALID
jq_failure 'any($keys[]' SETTINGS_MALFORMED
jq_failure '(keys)' SETTINGS_MALFORMED
jq_failure 'casevariant' PLAN_FAILED
jq_failure '. + [$k]' PLAN_FAILED
jq_failure '@base64' PLAN_FAILED
jq_failure 'select(.name == $n)' ENVIRONMENT_LIST_MALFORMED
jq_failure '=-r .[]' INCLUDE_KEYS_UNPARSEABLE
jq_failure '=length' INCLUDE_KEYS_UNPARSEABLE

begin "strict reports a missing swa-name with a phase and code"; IN_SWA_NAME=""; strict_invalid SWA_NAME_REQUIRED; end
begin "strict reports an unknown direction with a phase and code"; IN_DIRECTION=sideways; strict_invalid DIRECTION_INVALID; end
begin "strict reports an unknown overwrite value with a phase and code"; IN_OVERWRITE=maybe; strict_invalid OVERWRITE_INVALID; end

begin "strict logs no values when tracing is inherited (SHELLOPTS=xtrace)"
default_fixture; IN_XTRACE=1; run
expect_rc 0; expect_outputs true 2 0; expect_no_leak
end
begin "strict does not trace a pasted NAME=value under inherited tracing"
default_fixture; IN_XTRACE=1; IN_INCLUDE=$'APP_MODE\nAPI_KEY=synthetic-pasted-secret'; run
expect_rejected_before_azure INCLUDE_KEYS_INVALID
end

begin "strict reads exclude-keys separated by commas, newlines and whitespace"
IN_EXCLUDE=$' NOPE_ONE ,\n  API_* \r\n'; strict_invalid APPROVED_KEY_EXCLUDED
end

# ---------- legacy mode (strict=false) ----------

legacy_fixture() {
  IN_STRICT=false; IN_INCLUDE=""; IN_TARGET=staging
  environments develop staging featurelongprevi
  settings develop '{"A":"synthetic-a","B":"synthetic-b","C":"synthetic-c","D":""}'
  settings staging '{"B":"synthetic-old-b","C":""}'
}

begin "legacy: add-only adds missing and empty-in-target keys, skips existing and empty-source keys"
legacy_fixture; run
expect_rc 0; expect_calls "LIST_ENV" "LIST_ENV" "READ develop" "READ staging" "SET staging A,C"
expect_outputs true 2 0
expect_settings staging '{"B":"synthetic-old-b","C":"synthetic-c","A":"synthetic-a"}'
end

begin "legacy: overwrite=true also updates differing values"
legacy_fixture; IN_OVERWRITE=true; run
expect_rc 0; expect_calls "LIST_ENV" "LIST_ENV" "READ develop" "READ staging" "SET staging A,B,C"
expect_outputs true 3 0
end

begin "legacy: DEVELOPMENT_ and excluded keys are not synced to production"
legacy_fixture; IN_TARGET=production; IN_EXCLUDE="GALLERY_*"
settings develop '{"PLAIN":"synthetic-plain","DEVELOPMENT_DEBUG":"synthetic-dbg","GALLERY_X":"synthetic-gallery"}'
settings production '{}'; run
expect_rc 0; expect_calls "LIST_ENV" "READ develop" "READ production" "SET production PLAIN"
end

begin "legacy: exclude-keys accepts comma, newline and whitespace separators"
legacy_fixture; IN_TARGET=production; IN_EXCLUDE=$'GALLERY_X,\n  GALLERY_Y ,GALLERY_Z\r\n'
settings develop '{"PLAIN":"synthetic-plain","GALLERY_X":"synthetic-1","GALLERY_Y":"synthetic-2","GALLERY_Z":"synthetic-3"}'
settings production '{}'; run
expect_rc 0; expect_calls "LIST_ENV" "READ develop" "READ production" "SET production PLAIN"
end

begin "legacy: Key Vault references are not copied to previews"
legacy_fixture
settings develop '{"PLAIN":"synthetic-plain","VAULT":"@Microsoft.KeyVault(SecretUri=https://synthetic.invalid/x)"}'
settings staging '{}'; run
expect_rc 0; expect_calls "LIST_ENV" "LIST_ENV" "READ develop" "READ staging" "SET staging PLAIN"
end

begin "legacy: a missing target slot still warns and exits 0 with synced=false"
legacy_fixture; IN_TARGET=nosuchslot; run
expect_rc 0; expect_has "::warning::Could not find target environment"; expect_outputs false 0 0; expect_no_writes
end

begin "legacy: fuzzy and truncated slot names still resolve"
legacy_fixture; IN_TARGET="feature/long-preview-branch"; settings featurelongprevi '{}'; run
expect_rc 0; expect_calls "LIST_ENV" "LIST_ENV" "READ develop" "READ featurelongprevi" "SET featurelongprevi A,B,C"
end

begin "legacy: an ambiguous slot name still fails"
legacy_fixture; environments develop feature-a1 feature-a2; IN_TARGET=feature; run
expect_failed; expect_no_writes; expect_no_outputs
end

begin "legacy: two-way writes in both directions"
legacy_fixture; settings develop '{"A":"synthetic-a"}'; settings staging '{"B":"synthetic-b"}'; IN_DIRECTION=two-way; run
expect_rc 0; expect_outputs true 1 1
expect_settings develop '{"A":"synthetic-a","B":"synthetic-b"}'; expect_settings staging '{"B":"synthetic-b","A":"synthetic-a"}'
end

begin "legacy: runs unchanged when the new inputs are absent from the environment"
legacy_fixture; IN_STRICT=absent; run
expect_rc 0; expect_outputs true 2 0
end

begin "legacy: an Azure CLI read failure still fails the step"
legacy_fixture; fail_op list-settings.develop 4; run
expect_failed; expect_no_writes; expect_no_outputs
end

begin "include-keys without strict=true is rejected rather than silently ignored"
legacy_fixture; IN_INCLUDE="A"; run
expect_failed; expect_no_calls; expect_no_outputs; expect_has "include-keys is only supported with strict=true"
end

begin "tracing stays off for a pasted NAME=value when strict=false (include-keys rejection)"
legacy_fixture; IN_XTRACE=1; IN_INCLUDE=$'API_KEY=synthetic-pasted-secret'; run
expect_failed; expect_no_calls; expect_no_outputs; expect_no_leak
end
begin "tracing stays off for a pasted NAME=value when strict is invalid"
legacy_fixture; IN_XTRACE=1; IN_STRICT=yes; IN_INCLUDE=$'API_KEY=synthetic-pasted-secret'; run
expect_failed; expect_no_calls; expect_no_outputs; expect_no_leak
end
begin "legacy mode keeps an inherited trace when include-keys is not in use"
legacy_fixture; IN_XTRACE=1; run
expect_rc 0; expect_has "+ echo "
end

# ---------- action wiring ----------

begin "action.yml declares every input and passes it to scripts/sync-settings.sh"
yml="$ROOT/action.yml"
for pair in swa-name:SWA_NAME resource-group:RESOURCE_GROUP source-environment:SOURCE_ENVIRONMENT \
  target-environment:TARGET_ENVIRONMENT direction:DIRECTION overwrite:OVERWRITE exclude-keys:EXCLUDE_KEYS \
  include-keys:INCLUDE_KEYS strict:STRICT; do
  input="${pair%%:*}"; var="${pair##*:}"
  if ! grep -Eq "^  ${input}:\$" "$yml"; then bad "input $input is not declared"; fi
  if ! grep -Fq "$var: \${{ inputs.$input }}" "$yml"; then bad "$var is not wired to inputs.$input"; fi
done
declared="$(awk '/^inputs:/{f=1;next} /^outputs:/{f=0} f && /^  [a-z][a-z-]*:$/' "$yml" | wc -l | tr -d ' ')"
if [[ "$declared" != "9" ]]; then bad "$declared inputs declared; update this test and the env wiring together"; fi
if ! grep -Fq "PS4: '+ '" "$yml"; then bad "action.yml must pin PS4 so a custom trace prefix cannot expand inputs"; fi
if ! grep -Fq 'scripts/sync-settings.sh' "$yml"; then bad "action.yml does not run scripts/sync-settings.sh"; fi
if ! awk '/^  strict:/{f=1} f&&/default:/{print;exit}' "$yml" | grep -Fq "'false'"; then bad "strict must default to 'false'"; fi
if ! awk '/^  include-keys:/{f=1} f&&/default:/{print;exit}' "$yml" | grep -Fq "''"; then bad "include-keys must default to ''"; fi
end

echo ""
echo "$PASSED of $CASES cases passed"
if [[ $FAILED -gt 0 ]]; then echo "$FAILED failed"; exit 1; fi
