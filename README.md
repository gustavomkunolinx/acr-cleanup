# ACR Cleanup

As part of the Continuous Integration process, new builds are generated containing enhancements, modifications, or bug fixes. For containerized application deployments, Docker images are created and uploaded to a container registry. Over time the registry fills up and storage costs grow. This project contains a Bash script to safely and efficiently clean up old images from Azure Container Registry (ACR).

## Features

- **Inventory phase** — discovers all images matching deletion criteria and writes a persistent CSV inventory file before any deletion occurs
- **Parallel processing** — configurable concurrency (default: 10 workers) for fast execution at scale
- **Retry logic** — up to 3 retries per image with exponential backoff (60 s → 90 s → 120 s)
- **Resumable** — re-uses an existing inventory file on restart; already-deleted images are never reprocessed
- **Dry-run mode** — shows what would be deleted without making any changes
- **Multi-format reports** — generates Markdown, JSON, and CSV summary reports with image counts and storage metrics

## Getting Started

The script runs inside a Docker container. It can be scheduled via any CI/CD system (GitHub Actions, Azure Pipelines, cron, etc.).

## Prerequisites

- An Azure Service Principal with the **AcrDelete** role on the target registry
- Docker (to run the container) or Bash + Azure CLI + `jq` + `util-linux` + `bc` (to run directly)
- For age-based deletion (`NoOfDays`): image tags must follow the convention `<name>_YYYYMMDD[.revision]`
- For count-based deletion (`NoOfKeptImages`): any tag format is supported

## Environment Variables

### Required

| Variable | Description |
|----------|-------------|
| `ServicePrincipalClientId` | Azure Service Principal application (client) ID |
| `ServicePrincipalClientSecret` | Azure Service Principal secret/key |
| `ServicePrincipalTenant` | Azure Tenant ID (GUID) |
| `ContainerRegistryName` | Name of the Azure Container Registry |

### Optional

| Variable | Default | Description |
|----------|---------|-------------|
| `SubscriptionId` | — | Azure subscription ID or name; required when the service principal has access to multiple subscriptions |
| `NoOfDays` | `30` | Delete images whose tag date is older than this many days |
| `NoOfKeptImages` | `0` | Keep this many most-recent images per repository; when `> 0` overrides `NoOfDays` |
| `DRY_RUN` | `false` | Set to `true` to preview deletions without making any changes |
| `CONCURRENCY` | `10` | Number of parallel deletion workers |
| `OUTPUT_DIR` | `.` | Directory where inventory and report files are written |
| `RESUME` | `true` | Re-use the most recent inventory file in `OUTPUT_DIR` instead of re-scanning |

> **Legacy names accepted**: `ServicePrincipalId`, `ServicePrincipalPass`, `AzureRegistryName`, `SubscriptionName`, and `DryRun` are still recognised with a deprecation warning and automatically mapped to their new equivalents.

## Output Files

All files are written to `OUTPUT_DIR` and include a UTC timestamp in their name:

| File | Description |
|------|-------------|
| `acr-cleanup-inventory-<timestamp>.csv` | Per-image inventory with status tracking |
| `acr-cleanup-report-<timestamp>.md` | Human-readable Markdown summary |
| `acr-cleanup-report-<timestamp>.json` | Machine-readable JSON summary |
| `acr-cleanup-report-<timestamp>.csv` | Flat CSV summary for spreadsheet import |

## Examples

### Delete images older than 90 days (dry run)

```bash
docker run \
    -e ServicePrincipalTenant=<tenant-id> \
    -e ServicePrincipalClientId=<client-id> \
    -e ServicePrincipalClientSecret=<client-secret> \
    -e ContainerRegistryName=my-registry \
    -e NoOfDays=90 \
    -e DRY_RUN=true \
    -v "$(pwd)/output:/app/output" \
    <image-name>
```

### Delete images older than 30 days (default)

```bash
docker run \
    -e ServicePrincipalTenant=<tenant-id> \
    -e ServicePrincipalClientId=<client-id> \
    -e ServicePrincipalClientSecret=<client-secret> \
    -e ContainerRegistryName=my-registry \
    -v "$(pwd)/output:/app/output" \
    <image-name>
```

### Keep only the 5 most recent images per repository

```bash
docker run \
    -e ServicePrincipalTenant=<tenant-id> \
    -e ServicePrincipalClientId=<client-id> \
    -e ServicePrincipalClientSecret=<client-secret> \
    -e ContainerRegistryName=my-registry \
    -e NoOfKeptImages=5 \
    -v "$(pwd)/output:/app/output" \
    <image-name>
```

### Resume an interrupted run

```bash
docker run \
    -e ServicePrincipalTenant=<tenant-id> \
    -e ServicePrincipalClientId=<client-id> \
    -e ServicePrincipalClientSecret=<client-secret> \
    -e ContainerRegistryName=my-registry \
    -e RESUME=true \
    -v "$(pwd)/output:/app/output" \
    <image-name>
```

### Using docker-compose

Copy `.env.template` to `.env`, fill in the values, then run:

```bash
docker compose up
```

## Using a .env file

For local use, copy `.env.template` to `.env` and populate the values. The script loads `.env` automatically if the required variables are not already set in the environment.

```bash
cp .env.template .env
# edit .env with your values
bash acr-cleanup.sh
```
