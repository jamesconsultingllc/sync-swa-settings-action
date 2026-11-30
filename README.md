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
- �📊 **Detailed Logging** - Shows exactly which settings are added or updated

## Prerequisites

- Azure CLI must be logged in before using this action
- Requires `az staticwebapp` permissions on the target SWA

## Quick Start

```yaml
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

## Outputs

| Output | Description | Example |
|--------|-------------|---------|
| `settings-synced` | Whether any settings were synced | `true` |
| `source-to-target-count` | Number of settings synced source → target | `3` |
| `target-to-source-count` | Number of settings synced target → source | `0` |

## Examples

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
    steps:
      - uses: actions/checkout@v4
      
      - name: Resolve Environment
        id: resolve-env
        uses: jamesconsultingllc/resolve-swa-environment-action@v1
      
      - name: Build and Deploy
        uses: Azure/static-web-apps-deploy@v1
        with:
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
storage connection string:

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

## Environment Detection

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

- **Missing target environment**: Logs a warning and lists available environments
- **Missing source environment**: Fails and lists available environments
- **Ambiguous environment name**: Fails and lists the matching environments
- **Permission or Azure CLI errors**: Fail the step (never reported as "0 settings synced")
- **Empty settings**: Handles gracefully, reports 0 settings synced

## Requirements

- GitHub Actions runner with `bash` 3.2 or later (including macOS's default), `jq`, and the Azure CLI (all included in ubuntu-latest)
- Azure CLI must be logged in with appropriate permissions
- SWA must exist and be accessible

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
