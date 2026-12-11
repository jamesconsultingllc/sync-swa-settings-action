# Sync Azure SWA Settings Action

[![GitHub Marketplace](https://img.shields.io/badge/Marketplace-Sync%20Azure%20SWA%20Settings-blue?logo=github)](https://github.com/marketplace/actions/sync-azure-swa-settings)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

A GitHub Action to synchronize app settings between Azure Static Web App environments. Perfect for keeping preview environments in sync with development or production settings.

## Features

- 🔄 **One-Way Sync** - Copy settings from source to target environment
- ↔️ **Two-Way Sync** - Synchronize settings in both directions
- ➕ **Add Only Mode** - Only add missing settings, never overwrite (default)
- 📝 **Overwrite Mode** - Update existing settings with different values
- 🎯 **Smart Detection** - Automatically finds environments by pattern matching
- � **Dev-Only Settings** - Settings prefixed with `DEVELOPMENT_` are never synced to production
- 📊 **Detailed Logging** - Shows exactly which settings are added or updated
- 🔒 **Strict Promotion** - Fail-closed, add-only promotion of an explicit allowlist of non-secret settings (see [Strict Promotion](#strict-promotion))

## Prerequisites

The examples sign in with `azure/login@v2` using OpenID Connect (OIDC). Three separate permissions are involved:

1. **GitHub:** Give each job that calls `azure/login` `permissions: { id-token: write }` so it can request an OIDC token. This does not grant Azure access. Add `contents: read` if that job checks out or otherwise reads repository contents; the sync action itself does not need it.
2. **Microsoft Entra ID:** Configure a federated identity credential on the app registration or user-assigned managed identity. Its issuer, audience and subject must match the job's GitHub token. Restrict trust to the intended repository and context: a branch, a pull request or a GitHub environment. See [Configuring OpenID Connect in Azure](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-azure).
3. **Azure RBAC:** At the Static Web App resource, grant that identity only the operations it needs: list environments, read source and target app settings, and write settings in the direction being synced. Deleting a preview, as in the GitFlow example, requires separate permission; a sync-only job does not need it.

## Quick Start

Save this as `.github/workflows/sync-settings.yml`. Set the three GitHub Actions secrets shown below to your Azure IDs, and replace the app, resource group and environment names with yours.

```yaml
name: Sync SWA settings
on: workflow_dispatch

jobs:
  sync:
    runs-on: ubuntu-latest
    permissions:
      id-token: write
    steps:
      - name: Azure Login
        uses: azure/login@v2
        with:
          client-id: ${{ secrets.AZURE_CLIENT_ID }}
          tenant-id: ${{ secrets.AZURE_TENANT_ID }}
          subscription-id: ${{ secrets.AZURE_SUBSCRIPTION_ID }}

      - name: Sync Settings
        uses: jamesconsultingllc/sync-swa-settings-action@v1
        with:
          swa-name: my-static-web-app
          resource-group: my-resource-group
          source-environment: development
          target-environment: featuremyfeature
```

## Inputs

| Input | Description | Required | Default |
|-------|-------------|----------|---------|
| `swa-name` | Azure Static Web App name | Yes | - |
| `resource-group` | Azure resource group containing the SWA | Yes | - |
| `source-environment` | Source environment (slot name, or "production" / empty) | Yes | - |
| `target-environment` | Target environment (slot name, or "production" / empty) | Yes | - |
| `direction` | Sync direction: "one-way" or "two-way" | No | `one-way` |
| `overwrite` | Overwrite existing settings with different values | No | `false` |
| `exclude-keys` | Comma- or newline-separated names or glob patterns (e.g. `GALLERY_*`) never synced in either direction | No | - |
| `include-keys` | **Strict mode only.** Comma- or newline-separated exact names of the non-secret settings approved for promotion (no globs, `=` or internal whitespace). Required when `strict` is `true`; rejected when it is `false` | No | - |
| `strict` | `true` for fail-closed, add-only promotion of the `include-keys` allowlist (see [Strict Promotion](#strict-promotion)) | No | `false` |

## Outputs

| Output | Description | Example |
|--------|-------------|---------|
| `settings-synced` | Whether any settings were synced | `true` |
| `source-to-target-count` | Number of settings synced source → target | `3` |
| `target-to-source-count` | Number of settings synced target → source | `0` |

## Examples

The step-only examples replace **Sync Settings** in the [Quick Start](#quick-start). Keep the Azure Login step before them in the same job, with `id-token: write` on that job.

### Copy Settings to Preview Environment

When deploying a feature branch, copy settings from development:

```yaml
- name: Sync Settings from Development
  uses: jamesconsultingllc/sync-swa-settings-action@v1
  with:
    swa-name: my-swa
    resource-group: my-rg
    source-environment: development
    target-environment: featuremyfeature
    direction: one-way
    overwrite: 'true'  # Ensure preview matches development
```

### Promote Settings to Production

When merging to main, sync settings from staging:

```yaml
- name: Sync Settings to Production
  uses: jamesconsultingllc/sync-swa-settings-action@v1
  with:
    swa-name: my-swa
    resource-group: my-rg
    source-environment: staging
    target-environment: production
    direction: one-way
    overwrite: 'false'  # Only add new settings, don't overwrite existing
```

### Sync New Settings Back to Development

When closing a feature PR, sync any new settings back to development:

```yaml
- name: Sync New Settings to Development
  uses: jamesconsultingllc/sync-swa-settings-action@v1
  with:
    swa-name: my-swa
    resource-group: my-rg
    source-environment: featuremyfeature
    target-environment: development
    direction: one-way
    overwrite: 'false'  # Only add new settings
```

### Two-Way Sync Between Environments

Keep two environments in complete sync:

```yaml
- name: Two-Way Sync
  uses: jamesconsultingllc/sync-swa-settings-action@v1
  with:
    swa-name: my-swa
    resource-group: my-rg
    source-environment: development
    target-environment: staging
    direction: two-way
    overwrite: 'true'
```

### Complete GitFlow Workflow

```yaml
name: Azure SWA CI/CD

on:
  push:
    branches: [main, develop, 'feature/**']
  pull_request:
    types: [closed]
    branches: [develop]

jobs:
  deploy:
    if: github.event_name == 'push'
    runs-on: ubuntu-latest
    permissions:
      id-token: write
      contents: read
    steps:
      - uses: actions/checkout@v4
      
      - name: Resolve Environment
        id: resolve-env
        uses: jamesconsultingllc/resolve-swa-environment-action@v1
      
      - name: Build and Deploy
        uses: Azure/static-web-apps-deploy@v1
        with:
          action: upload
          azure_static_web_apps_api_token: ${{ secrets.AZURE_SWA_TOKEN }}
          deployment_environment: ${{ steps.resolve-env.outputs.target-slot }}
          app_location: "/"
          output_location: "dist"
      
      - name: Azure Login
        if: steps.resolve-env.outputs.is-preview == 'true'
        uses: azure/login@v2
        with:
          client-id: ${{ secrets.AZURE_CLIENT_ID }}
          tenant-id: ${{ secrets.AZURE_TENANT_ID }}
          subscription-id: ${{ secrets.AZURE_SUBSCRIPTION_ID }}
      
      - name: Copy Settings from Parent Environment
        if: steps.resolve-env.outputs.is-preview == 'true'
        uses: jamesconsultingllc/sync-swa-settings-action@v1
        with:
          swa-name: my-swa
          resource-group: my-rg
          source-environment: ${{ steps.resolve-env.outputs.source-environment }}
          target-environment: ${{ steps.resolve-env.outputs.target-environment }}
          direction: one-way
          overwrite: 'true'

  cleanup:
    if: github.event_name == 'pull_request' && github.event.action == 'closed'
    runs-on: ubuntu-latest
    permissions:
      id-token: write
      contents: read
    steps:
      - uses: actions/checkout@v4
      
      - name: Resolve Environments
        id: resolve
        uses: jamesconsultingllc/resolve-swa-environment-action@v1
        with:
          branch: ${{ github.event.pull_request.head.ref }}
      
      - name: Azure Login
        uses: azure/login@v2
        with:
          client-id: ${{ secrets.AZURE_CLIENT_ID }}
          tenant-id: ${{ secrets.AZURE_TENANT_ID }}
          subscription-id: ${{ secrets.AZURE_SUBSCRIPTION_ID }}
      
      - name: Sync New Settings to Development
        uses: jamesconsultingllc/sync-swa-settings-action@v1
        with:
          swa-name: my-swa
          resource-group: my-rg
          source-environment: ${{ steps.resolve.outputs.target-environment }}
          target-environment: development
          direction: one-way
          overwrite: 'false'  # Only add new settings
      
      - name: Delete Preview Environment
        run: |
          az staticwebapp environment delete \
            --name my-swa \
            --resource-group my-rg \
            --environment-name ${{ steps.resolve.outputs.target-environment }} \
            --yes
```

## Sync Behavior

### Add Only Mode (default)

When `overwrite: 'false'`:

| Source Setting | Target Setting | Action |
|---------------|----------------|--------|
| `API_URL=https://dev.api.com` | (missing) | ✅ ADD |
| `API_URL=https://dev.api.com` | `API_URL=https://old.api.com` | ⏭️ SKIP |
| `API_URL=https://dev.api.com` | `API_URL=https://dev.api.com` | ⏭️ SKIP |

### Overwrite Mode

When `overwrite: 'true'`:

| Source Setting | Target Setting | Action |
|---------------|----------------|--------|
| `API_URL=https://dev.api.com` | (missing) | ✅ ADD |
| `API_URL=https://dev.api.com` | `API_URL=https://old.api.com` | ✅ UPDATE |
| `API_URL=https://dev.api.com` | `API_URL=https://dev.api.com` | ⏭️ SKIP |

### What's NOT Synced

- Settings are only **added** or **updated**, never **deleted**
- Deleting settings from source does NOT remove them from target
- This is intentional for safety - manual cleanup is required for obsolete settings
- **DEVELOPMENT_ prefixed settings are never synced to production** (see below)

### Development-Only Settings

Settings prefixed with `DEVELOPMENT_` are treated as development-only and will **never be synced to the production slot**. This allows you to maintain development-specific configurations (like debug flags, test endpoints, or feature toggles) that should not exist in production.

| Source | Target | Setting | Action |
|--------|--------|---------|--------|
| development | preview | `DEVELOPMENT_DEBUG=true` | ✅ Synced |
| preview | development | `DEVELOPMENT_DEBUG=true` | ✅ Synced |
| development | production | `DEVELOPMENT_DEBUG=true` | ⏭️ SKIP |
| preview | production | `DEVELOPMENT_DEBUG=true` | ⏭️ SKIP |
| staging | production | `DEVELOPMENT_DEBUG=true` | ⏭️ SKIP |

This behavior is automatic and cannot be disabled. Use the `DEVELOPMENT_` prefix for any settings that should only exist in non-production environments.

## Excluding Settings

Use `exclude-keys` for settings that must differ per environment, such as a preview's own
storage connection string. This step assumes Azure Login and the `resolve-env` step from the GitFlow job above:

```yaml
- uses: jamesconsultingllc/sync-swa-settings-action@v1
  with:
    swa-name: my-app
    resource-group: my-rg
    source-environment: production
    target-environment: ${{ steps.resolve-env.outputs.target-environment }}
    exclude-keys: GALLERY_STORAGE_CONNECTION_STRING, TEST_*
```

All changed settings for an environment are written in a single Azure CLI call.

Key Vault references (`@Microsoft.KeyVault(...)`) are never copied into non-production
environments, because Static Web Apps resolves them only in production. Set plain values for
previews instead, for example from a separate Key Vault in your workflow.

## Strict Promotion

Strict mode (`strict: 'true'`, available from v1.3.0) promotes a reviewed allowlist of **non-secret** settings
from a source environment to a target environment (typically `develop` → `production`), failing instead of
guessing when anything is off. The default (`strict: 'false'`) keeps the behaviour described above, unchanged.

Use this `jobs:` block in a workflow with a trusted promotion trigger.

```yaml
jobs:
  promote:
    runs-on: ubuntu-latest
    permissions:
      id-token: write
    # Recommended: make this the only workflow that writes production settings (see "Concurrency" below)
    concurrency:
      group: swa-production-settings
      cancel-in-progress: false
    steps:
      - name: Azure Login
        uses: azure/login@v2
        with:
          client-id: ${{ secrets.AZURE_CLIENT_ID }}
          tenant-id: ${{ secrets.AZURE_TENANT_ID }}
          subscription-id: ${{ secrets.AZURE_SUBSCRIPTION_ID }}

      - name: Promote approved settings to production
        uses: jamesconsultingllc/sync-swa-settings-action@v1
        with:
          swa-name: my-swa
          resource-group: my-rg
          source-environment: develop
          target-environment: production
          strict: 'true'
          include-keys: |
            VITE_API_BASE_URL
            VITE_FEATURE_FLAG
```

### Rules

| Rule | Behaviour |
|------|-----------|
| Direction | Source → target only. Strict mode requires `direction: one-way` and `overwrite: 'false'`, never writes to the source, and **never accepts `production` as the source**: settings only flow towards production |
| Allowlist | Only the exact names in `include-keys` are considered. The list is *your* classification of what is non-secret; the action does not detect secrets by name. Secrets stay manually managed in each environment |
| Add-only | A key that already exists in the target is never changed. **Key existence decides, not truthiness**: an existing empty value is preserved, not refilled |
| Approved keys must be promotable | Every approved key must exist in the source, whether or not the target already has it. A source value that is empty or whitespace-only, and would be added, stops the promotion; so does one containing a NUL character, which cannot be written faithfully. A source value that is (or contains) a Key Vault reference (`@Microsoft.KeyVault(`, any case) stops it |
| Exclusions win | `exclude-keys` and the `DEVELOPMENT_` prefix rule (when the target is `production`) still apply: an approved key they match is an **error**, never a silent skip and never copied |
| Exact environments | Source and target must be set explicitly (`production` for the production slot) and are matched by exact name: no sanitizing, no prefix or truncation matching, no empty-means-production. `default`, which is Azure's own name for the production environment, is rejected in any capitalisation (`ENVIRONMENT_RESERVED`) so it cannot be used to sidestep the production safeguards: write `production`. A missing, ambiguous or identical source/target fails the step; a missing target is **not** a warning with exit code 0 |
| Well-formed data | Settings returned by the Azure CLI must be a single flat JSON object whose values are strings (or null). Anything else, such as a wrapped `{"properties": {...}}` or nested value, fails rather than risk an existing key looking absent. The environment list must likewise be an array in which every record has a string `name`; a record that cannot be interpreted fails the step instead of being skipped |
| Validate first | Every approved key is validated before the single write. If any check fails, nothing is written and no step outputs are set. This guarantee covers failures *before* the write only; see "A failed or timed-out write" below |
| No values in logs | Setting values are never printed, including in Azure CLI and `jq` errors, whose output is discarded, and shell tracing is switched off. Nothing the CLI returns is echoed, so a missing environment is reported without listing the ones that exist. Failures report only a phase, a stable error code and the CLI's exit status |

All inputs (`include-keys` entries, `direction`, `overwrite`, environment names, the `exclude-keys` and
`DEVELOPMENT_` conflicts) are validated **before** any Azure CLI call. An invalid `include-keys` entry is reported by
position only, because it may be a pasted `NAME=value`. `include-keys` entries may be separated by commas or newlines;
surrounding whitespace and blank entries are ignored, and duplicates are collapsed. `include-keys` with
`strict: 'false'` is rejected rather than ignored, so an allowlist can never be silently inactive.

`include-keys` is an ordinary, unmasked action input, so GitHub Actions prints it in the step log like any other
`with:` value. List setting **names only**; never paste a `NAME=value` pair (such an entry is rejected, but a value
written into a workflow file is already exposed by the file itself and the runner's input log).

Strict mode decodes values with `base64 -d`, as the legacy path does (GNU coreutils and the GitHub-hosted Ubuntu and
macOS runners, which CI covers). On a `base64` that does not decode with `-d` it stops with `BASE64_UNSUPPORTED`
before any Azure CLI call, rather than risk writing a re-encoded value.

### A failed or timed-out write has an unknown outcome

The promotion ends with one `az staticwebapp appsettings set` call. If that call fails (`phase=write`) or the job times
out or is cancelled while it runs, the Azure CLI may already have applied the change, wholly or partly, before the
failure was reported. Step outputs are not set in that case, which does **not** mean nothing changed. Do not simply
re-run: first inspect the target's settings (in the Azure portal, or with `az staticwebapp appsettings list --name
<swa-name> --resource-group <resource-group> --query "keys(properties)"`, which lists names only; add
`--environment-name <slot>` when the target is not production) to see which approved keys now exist, then decide. The
earlier phases (`input`, `resolve-*`, `read-*`, `plan`) fail before anything is written, and say so with `nothing was
written`; the `write` phase never does.

Failures look like `::error::Strict promotion failed (phase=read-source, code=AZ_CLI_FAILED, exit-status=1): ...`.
Codes include `SWA_NAME_REQUIRED`, `RESOURCE_GROUP_REQUIRED`, `INCLUDE_KEYS_EMPTY`, `INCLUDE_KEYS_INVALID`, `DIRECTION_INVALID`, `OVERWRITE_INVALID`,
`ENVIRONMENT_EMPTY`, `ENVIRONMENT_INVALID`, `ENVIRONMENT_RESERVED`, `SOURCE_IS_PRODUCTION`, `ENVIRONMENT_SAME`, `ENVIRONMENT_NOT_FOUND`,
`ENVIRONMENT_AMBIGUOUS`, `ENVIRONMENT_LIST_MALFORMED`, `BASE64_UNSUPPORTED`, `APPROVED_KEY_EXCLUDED`,
`APPROVED_KEY_DEV_ONLY`, `AZ_CLI_FAILED`, `SETTINGS_MALFORMED`,
`INCLUDE_KEYS_UNPARSEABLE`, `PLAN_FAILED` and `APPROVED_KEYS_REJECTED` (per-key reasons are listed above it, by name
only).

### Migrating from a legacy promotion

Add `strict: 'true'` and an `include-keys` list to the existing promotion step. Differences to expect:

| | Legacy (`strict: 'false'`) | Strict |
|---|---|---|
| Which settings | Every setting not excluded | Only `include-keys` |
| Target value is empty | Treated as missing and filled in | Preserved (key exists) |
| Source value empty | Skipped | Error if it would be added; a key the target already has is left untouched |
| Key Vault reference in source | Copied to production | Error |
| Missing target environment | Warning, exit code 0 | Error |
| Environment names | Fuzzy (sanitized / prefix / truncated) | Exact |
| `DEVELOPMENT_` key to production | Skipped | Error if approved |
| Source environment | Any | Never `production` |
| Azure CLI / `jq` output | Passed through to the log | Discarded |

Outputs (`settings-synced`, `source-to-target-count`, `target-to-source-count`) keep their meaning; the last is always `0`.

**The allowlist is a classification you make, not a safeguard the action can verify.** The action cannot recognise a
secret by its name or value: if a secret is listed in `include-keys`, its plain value **will be copied** (only Key Vault
references are refused). List non-secret names only, and keep setting secrets by hand in each environment.

### Concurrency: a residual read-modify-write race

`az staticwebapp appsettings set` reads the environment's current settings, merges the new ones and writes the whole
set back. That is not atomic, and the action cannot make it so. A change made to the target by anything else
(another workflow, the portal, the CLI) between the CLI's read and its write can be lost, and a key that something
else creates in the target after the plan was made can be overwritten by the planned value, so add-only holds for the
state the plan saw, not for concurrent writers. The target read done by
strict mode to plan the promotion is a check, not a lock.

**Require an exclusive writer for the target's settings while a promotion runs**: route every workflow that writes
production settings through one `concurrency` group (as above) with `cancel-in-progress: false`, and avoid manual
edits during the run. Without that, preservation of concurrent external edits cannot be guaranteed.

Setting values are passed to the Azure CLI as command-line arguments, as in every mode; run this action only on
runners you trust.

## Environment Detection

This section describes the default (`strict: 'false'`) behaviour. Strict mode matches environment names exactly.

The action automatically finds environments by pattern matching:

1. For `production` (or empty) → Uses the production slot directly
2. For named environments → Uses the environment with that exact name, then its sanitized form
   (letters and numbers, lowercase)
3. Otherwise → Uses a slot whose name starts with the sanitized name, or a slot of 16+ characters that the
   sanitized name starts with (Static Web Apps truncates long preview names, so `feature/long-preview-branch`
   finds `featurelongprevi`), **only if exactly one slot qualifies**. If several do, the step fails instead of
   guessing, so settings are never written to the wrong preview. Short slots such as `main` never match
   longer names such as `maintenance`.

## Error Handling

These describe the default mode; strict mode fails on every problem instead (see [Strict Promotion](#strict-promotion)).

- **Missing target environment**: Logs a warning and lists available environments
- **Missing source environment**: Fails and lists available environments
- **Ambiguous environment name**: Fails and lists the matching environments
- **Permission or Azure CLI errors**: Fail the step (never reported as "0 settings synced")
- **Empty settings**: Handles gracefully, reports 0 settings synced

## Requirements

- GitHub Actions runner with `bash` 3.2 or later (including macOS's default), `jq`, and the Azure CLI (all included in ubuntu-latest)
- Azure CLI must be logged in with appropriate permissions
- SWA must exist and be accessible

## Development

The action logic lives in [`scripts/sync-settings.sh`](scripts/sync-settings.sh). The tests run that script against a
mock Azure CLI, so they need no Azure access and use only synthetic values:

```bash
bash tests/run-tests.sh   # needs bash and jq
```

## Related Actions

- [resolve-swa-environment-action](https://github.com/jamesconsultingllc/resolve-swa-environment-action) - Resolve environments from branch names
- [manage-storage-cors-action](https://github.com/jamesconsultingllc/manage-storage-cors-action) - Manage CORS for preview environments

## License

MIT License - see [LICENSE](LICENSE) for details.

## Contributing

Contributions are welcome! Please feel free to submit a Pull Request.

## Support

- 🐛 [Report Issues](https://github.com/jamesconsultingllc/sync-swa-settings-action/issues)
- 💡 [Request Features](https://github.com/jamesconsultingllc/sync-swa-settings-action/issues/new)
- 📖 [Documentation](https://github.com/jamesconsultingllc/sync-swa-settings-action#readme)
