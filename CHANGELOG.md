# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

---

## [2.0.0] - 2026-06-03

### Added

- **Inventory phase**: discovers all images matching deletion criteria and writes a persistent CSV file (`acr-cleanup-inventory-<timestamp>.csv`) before any deletion occurs; columns: `image_name`, `repository`, `tag`, `size_bytes`, `created_date`, `last_updated_date`, `status`, `retry_count`, `error_message`
- **Parallel processing**: configurable worker concurrency via `CONCURRENCY` env var (default: `10`); uses background subshells throttled with `wait -n`
- **Retry logic**: up to 3 retries per image with exponential backoff (60 s → 90 s → 120 s) via `delete_image_with_retry()`
- **Atomic status updates**: `update_image_status()` uses `flock` for mutual exclusion across parallel workers; rewrites CSV rows atomically via `mktemp` + `mv`
- **Resumability**: `RESUME=true` (default) reuses the most recent inventory file in `OUTPUT_DIR`, skipping already-deleted images on restart
- **Multi-format reports**: `generate_report()` writes Markdown, JSON, and CSV summary reports to `OUTPUT_DIR` containing image counts and storage metrics (total consumed, reclaimed, remaining)
- **Structured logging**: `log_info` / `log_warn` / `log_error` helpers with UTC timestamps on every line
- **`format_bytes()` helper**: converts raw byte counts to human-readable KB/MB/GB using `bc`
- **New environment variables**: `CONCURRENCY`, `OUTPUT_DIR`, `RESUME`, `DRY_RUN`
- **`.env.template`**: documented template for all variables with descriptions and defaults
- **`Dockerfile`**: installs `jq`, `util-linux` (provides `flock`), and `bc` via `apk`
- **`docker-compose.yml`**: adds `./output:/app/output` volume mount; exposes all new env vars

### Changed

- **Env var names standardised** to match docker-compose conventions:
  - `ServicePrincipalId` → `ServicePrincipalClientId`
  - `ServicePrincipalPass` → `ServicePrincipalClientSecret`
  - `AzureRegistryName` → `ContainerRegistryName`
  - `SubscriptionName` → `SubscriptionId`
  - `DryRun` → `DRY_RUN`
- **Manifest metadata** fetched via `az acr repository show-manifests --detail` (parsed with `jq`) instead of `az acr repository show-tags`, enabling size and last-update metadata per image
- **`set -euo pipefail`** added for stricter error handling
- **Azure login** uses `--output none` to suppress verbose JSON output
- **`README.md`** fully rewritten: removed PowerShell references, updated all parameter names, added Features, Output Files, and `.env` usage sections

### Deprecated

- `ServicePrincipalId`, `ServicePrincipalPass`, `AzureRegistryName`, `SubscriptionName`, `DryRun` — still accepted with a deprecation warning and automatically mapped to their new equivalents; will be removed in a future release

### Removed

- `remove_image()` — replaced by `delete_worker()` + `delete_image_with_retry()`
- Sequential per-repository tag loop — replaced by `collect_inventory()` + `process_inventory()`
- `ResourceGroupName` env var from `docker-compose.yml` (was never used by the script)

---

## [1.0.0] - initial release

- Bash script to delete ACR images by age (`NoOfDays`) or by count (`NoOfKeptImages`)
- Dry-run support via `DryRun=true`
- Skips tags named `latest` and `migration-latest`
- Authenticates via Azure Service Principal
- Runs inside an Alpine-based Docker container with Azure CLI
