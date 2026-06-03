#!/bin/bash
set -euo pipefail

# ─── Constants ────────────────────────────────────────────────────────────────
readonly MAX_RETRIES=3
readonly INITIAL_BACKOFF=60
readonly BACKOFF_INCREMENT=30

# ─── Logging ──────────────────────────────────────────────────────────────────
log_info()  { echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] [INFO]  $*"; }
log_warn()  { echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] [WARN]  $*" >&2; }
log_error() { echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] [ERROR] $*" >&2; }

# ---- Requirements 

# apt dependencies: jq, util-linux (flock), bc (format_bytes calculations)

# check for required commands
for cmd in az jq flock bc; do
    if ! command -v "$cmd" &>/dev/null; then
        log_error "Required command not found: $cmd. Please ensure it is installed and in the PATH."
        exit 1
    fi
done

# ─── format_bytes ─────────────────────────────────────────────────────────────
format_bytes() {
    local bytes="${1:-0}"
    [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
    if   [ "$bytes" -ge 1073741824 ]; then echo "$(echo "scale=2; $bytes/1073741824" | bc) GB"
    elif [ "$bytes" -ge 1048576    ]; then echo "$(echo "scale=2; $bytes/1048576" | bc) MB"
    elif [ "$bytes" -ge 1024       ]; then echo "$(echo "scale=2; $bytes/1024" | bc) KB"
    else echo "${bytes} B"
    fi
}

# ─── Load .env ────────────────────────────────────────────────────────────────
if [ -f .env ] && [ -z "${ServicePrincipalClientId:-}" ] && [ -z "${ServicePrincipalId:-}" ]; then
    set -a
    # shellcheck source=.env
    source .env
    set +a
fi

# ─── Env var compatibility: legacy → current names ────────────────────────────
if [ -n "${ServicePrincipalId:-}" ] && [ -z "${ServicePrincipalClientId:-}" ]; then
    log_warn "ServicePrincipalId is deprecated; use ServicePrincipalClientId"
    ServicePrincipalClientId="$ServicePrincipalId"
fi
if [ -n "${ServicePrincipalPass:-}" ] && [ -z "${ServicePrincipalClientSecret:-}" ]; then
    log_warn "ServicePrincipalPass is deprecated; use ServicePrincipalClientSecret"
    ServicePrincipalClientSecret="$ServicePrincipalPass"
fi
if [ -n "${AzureRegistryName:-}" ] && [ -z "${ContainerRegistryName:-}" ]; then
    log_warn "AzureRegistryName is deprecated; use ContainerRegistryName"
    ContainerRegistryName="$AzureRegistryName"
fi
if [ -n "${SubscriptionName:-}" ] && [ -z "${SubscriptionId:-}" ]; then
    log_warn "SubscriptionName is deprecated; use SubscriptionId"
    SubscriptionId="$SubscriptionName"
fi
if [ -n "${DryRun:-}" ] && [ -z "${DRY_RUN:-}" ]; then
    DRY_RUN="$DryRun"
fi

# ─── Validate required vars ───────────────────────────────────────────────────
missing=()
[ -z "${ServicePrincipalClientId:-}"     ] && missing+=("ServicePrincipalClientId")
[ -z "${ServicePrincipalClientSecret:-}" ] && missing+=("ServicePrincipalClientSecret")
[ -z "${ServicePrincipalTenant:-}"       ] && missing+=("ServicePrincipalTenant")
[ -z "${ContainerRegistryName:-}"        ] && missing+=("ContainerRegistryName")

if [ "${#missing[@]}" -gt 0 ]; then
    log_error "Missing required environment variables: ${missing[*]}"
    cat >&2 <<'USAGE'

Run the Docker container with:

  docker run \
      -e ServicePrincipalTenant=<value> \
      -e ServicePrincipalClientId=<value> \
      -e ServicePrincipalClientSecret=<value> \
      -e SubscriptionId=<value> \
      -e ContainerRegistryName=<value> \
      -e NoOfDays=30 \
      -e NoOfKeptImages=5 \
      -e DRY_RUN=true \
      -e CONCURRENCY=10 \
      -e OUTPUT_DIR=/app/output \
      <docker_image_name>
USAGE
    exit 1
fi

# ─── Optional vars with defaults ──────────────────────────────────────────────
CONCURRENCY="${CONCURRENCY:-10}"
OUTPUT_DIR="${OUTPUT_DIR:-.}"
RESUME="${RESUME:-true}"
DRY_RUN="${DRY_RUN:-false}"
NoOfDays="${NoOfDays:-30}"
NoOfKeptImages="${NoOfKeptImages:-0}"
TIMESTAMP="$(date -u '+%Y%m%dT%H%M%SZ')"
INVENTORY_FILE=""

mkdir -p "$OUTPUT_DIR"

# ─── update_image_status ──────────────────────────────────────────────────────
# Atomically updates a row's status/retry_count/error_message in the inventory
# CSV using flock for mutual exclusion across parallel workers.
update_image_status() {
    local image_name="$1" new_status="$2" retry_count="$3" error_message="${4:-}"
    local lock_file="${INVENTORY_FILE}.lock"
    local tmp_file
    tmp_file="$(mktemp)"

    (
        flock -x 200
        awk -F',' -v OFS=',' \
            -v img="$image_name" \
            -v st="$new_status" \
            -v rc="$retry_count" \
            -v err="$error_message" \
            'NR==1 { print; next }
             $1 == img { print $1,$2,$3,$4,$5,$6,st,rc,err; next }
             { print }' \
            "$INVENTORY_FILE" > "$tmp_file"
        mv "$tmp_file" "$INVENTORY_FILE"
    ) 200>"$lock_file"
}

# ─── delete_image_with_retry ──────────────────────────────────────────────────
# Attempts to delete an image up to MAX_RETRIES+1 times with exponential backoff.
# Backoff sequence: INITIAL_BACKOFF, INITIAL_BACKOFF+INCREMENT, ...
delete_image_with_retry() {
    local image_name="$1"
    local attempt=0
    local backoff="$INITIAL_BACKOFF"
    local err_file error_msg=""
    err_file="$(mktemp)"

    while [ "$attempt" -le "$MAX_RETRIES" ]; do
        update_image_status "$image_name" "Processing" "$attempt"

        if [ "$DRY_RUN" = "true" ]; then
            log_info "[DRY-RUN] Would delete: $image_name"
            update_image_status "$image_name" "Deleted" "$attempt"
            rm -f "$err_file"
            return 0
        fi

        log_info "Deleting [$((attempt+1))/$((MAX_RETRIES+1))]: $image_name"
        if az acr repository delete \
               --name "$ContainerRegistryName" \
               --image "$image_name" \
               --yes 2>"$err_file"; then
            log_info "Deleted: $image_name"
            update_image_status "$image_name" "Deleted" "$attempt"
            rm -f "$err_file"
            return 0
        fi

        error_msg="$(tr ',' ';' < "$err_file" | tr '\n' ' ')"
        attempt=$((attempt + 1))

        if [ "$attempt" -le "$MAX_RETRIES" ]; then
            log_warn "Retry $attempt/$MAX_RETRIES for $image_name in ${backoff}s — $error_msg"
            update_image_status "$image_name" "Failed" "$attempt" "$error_msg"
            sleep "$backoff"
            backoff=$((backoff + BACKOFF_INCREMENT))
        fi
    done

    log_error "Exhausted retries for: $image_name — $error_msg"
    update_image_status "$image_name" "Failed" "$attempt" "$error_msg"
    rm -f "$err_file"
    return 1
}

# ─── collect_inventory ────────────────────────────────────────────────────────
# Discovers all images matching the deletion criteria and writes them to a CSV
# inventory file. Skips collection and reuses an existing file when RESUME=true.
collect_inventory() {
    log_info "Collecting inventory from registry: $ContainerRegistryName"

    if [ "$RESUME" = "true" ]; then
        local existing
        existing="$(ls -t "$OUTPUT_DIR"/acr-cleanup-inventory-*.csv 2>/dev/null | head -1 || :)"
        if [ -n "$existing" ]; then
            log_info "Resuming from existing inventory: $existing"
            INVENTORY_FILE="$existing"
            return 0
        fi
    fi

    INVENTORY_FILE="$OUTPUT_DIR/acr-cleanup-inventory-${TIMESTAMP}.csv"
    printf 'image_name,repository,tag,size_bytes,created_date,last_updated_date,status,retry_count,error_message\n' \
        > "$INVENTORY_FILE"

    local repo_list
    repo_list="$(az acr repository list --name "$ContainerRegistryName" --output tsv)"

    while IFS= read -r repo; do
        [ -z "$repo" ] && continue
        log_info "Scanning repository: $repo"

        local manifests_json
        # Note: 'az acr repository show-manifests' is deprecated in newer Azure CLI versions.
        # Alternative: az acr manifest list-metadata --name <registry> --repository <repo>
        manifests_json="$(az acr repository show-manifests \
            --name "$ContainerRegistryName" \
            --repository "$repo" \
            --detail \
            --output json 2>/dev/null || echo '[]')"

        if [ "$NoOfKeptImages" -gt 0 ]; then
            # Count-based: keep N most recent tags per repo, mark the rest Pending
            local count=0
            while IFS=$'\t' read -r tag size_bytes created_date last_updated_date; do
                [ -z "$tag" ] && continue
                if [[ "$tag" == "latest" ]] || [[ "$tag" == *"migration"* ]]; then
                    log_info "Skipping tag: $repo:$tag"
                    continue
                fi
                if [ "$count" -ge "$NoOfKeptImages" ]; then
                    printf '%s,%s,%s,%s,%s,%s,Pending,0,\n' \
                        "${repo}:${tag}" "$repo" "$tag" \
                        "${size_bytes:-0}" "${created_date}" "${last_updated_date}" \
                        >> "$INVENTORY_FILE"
                fi
                count=$((count + 1))
            done < <(echo "$manifests_json" | jq -r '
                [ .[] | . as $m | .tags[]? |
                  [ ., ($m.imageSize // 0 | tostring), ($m.createdTime // ""), ($m.lastUpdateTime // "") ]
                ] | sort_by(.[3]) | reverse | .[] | @tsv
            ' 2>/dev/null || :)
        else
            # Age-based: mark images older than NoOfDays as Pending
            # Tag naming convention assumed: <prefix>_YYYYMMDD[.revision]
            local cutoff_date
            cutoff_date="$(date -d "-${NoOfDays} days" '+%Y%m%d')"

            while IFS=$'\t' read -r tag size_bytes created_date last_updated_date; do
                [ -z "$tag" ] && continue
                if [[ "$tag" == "latest" ]] || [[ "$tag" == "migration-latest" ]]; then
                    log_info "Skipping tag: $repo:$tag"
                    continue
                fi

# ─── Optional vars with defaults ──────────────────────────────────────────────
CONCURRENCY="${CONCURRENCY:-10}"
OUTPUT_DIR="${OUTPUT_DIR:-.}"
RESUME="${RESUME:-true}"
DRY_RUN="${DRY_RUN:-false}"
NoOfDays="${NoOfDays:-30}"
NoOfKeptImages="${NoOfKeptImages:-0}"
TIMESTAMP="$(date -u '+%Y%m%dT%H%M%SZ')"
INVENTORY_FILE=""

mkdir -p "$OUTPUT_DIR"

# ─── update_image_status ──────────────────────────────────────────────────────
# Atomically updates a row's status/retry_count/error_message in the inventory
# CSV using flock for mutual exclusion across parallel workers.
update_image_status() {
    local image_name="$1" new_status="$2" retry_count="$3" error_message="${4:-}"
    local lock_file="${INVENTORY_FILE}.lock"
    local tmp_file
    tmp_file="$(mktemp)"

    (
        flock -x 200
        awk -F',' -v OFS=',' \
            -v img="$image_name" \
            -v st="$new_status" \
            -v rc="$retry_count" \
            -v err="$error_message" \
            'NR==1 { print; next }
             $1 == img { print $1,$2,$3,$4,$5,$6,st,rc,err; next }
             { print }' \
            "$INVENTORY_FILE" > "$tmp_file"
        mv "$tmp_file" "$INVENTORY_FILE"
    ) 200>"$lock_file"
}

# ─── delete_image_with_retry ──────────────────────────────────────────────────
# Attempts to delete an image up to MAX_RETRIES+1 times with exponential backoff.
# Backoff sequence: INITIAL_BACKOFF, INITIAL_BACKOFF+INCREMENT, ...
delete_image_with_retry() {
    local image_name="$1"
    local attempt=0
    local backoff="$INITIAL_BACKOFF"
    local err_file error_msg=""
    err_file="$(mktemp)"

    while [ "$attempt" -le "$MAX_RETRIES" ]; do
        update_image_status "$image_name" "Processing" "$attempt"

        if [ "$DRY_RUN" = "true" ]; then
            log_info "[DRY-RUN] Would delete: $image_name"
            update_image_status "$image_name" "Deleted" "$attempt"
            rm -f "$err_file"
            return 0
        fi

        log_info "Deleting [$((attempt+1))/$((MAX_RETRIES+1))]: $image_name"
        if az acr repository delete \
               --name "$ContainerRegistryName" \
               --image "$image_name" \
               --yes 2>"$err_file"; then
            log_info "Deleted: $image_name"
            update_image_status "$image_name" "Deleted" "$attempt"
            rm -f "$err_file"
            return 0
        fi

        error_msg="$(tr ',' ';' < "$err_file" | tr '\n' ' ')"
        attempt=$((attempt + 1))

        if [ "$attempt" -le "$MAX_RETRIES" ]; then
            log_warn "Retry $attempt/$MAX_RETRIES for $image_name in ${backoff}s — $error_msg"
            update_image_status "$image_name" "Failed" "$attempt" "$error_msg"
            sleep "$backoff"
            backoff=$((backoff + BACKOFF_INCREMENT))
        fi
    done

    log_error "Exhausted retries for: $image_name — $error_msg"
    update_image_status "$image_name" "Failed" "$attempt" "$error_msg"
    rm -f "$err_file"
    return 1
}

# ─── collect_inventory ────────────────────────────────────────────────────────
# Discovers all images matching the deletion criteria and writes them to a CSV
# inventory file. Skips collection and reuses an existing file when RESUME=true.
collect_inventory() {
    log_info "Collecting inventory from registry: $ContainerRegistryName"

    if [ "$RESUME" = "true" ]; then
        local existing
        existing="$(ls -t "$OUTPUT_DIR"/acr-cleanup-inventory-*.csv 2>/dev/null | head -1 || :)"
        if [ -n "$existing" ]; then
            log_info "Resuming from existing inventory: $existing"
            INVENTORY_FILE="$existing"
            return 0
        fi
    fi

    INVENTORY_FILE="$OUTPUT_DIR/acr-cleanup-inventory-${TIMESTAMP}.csv"
    printf 'image_name,repository,tag,size_bytes,created_date,last_updated_date,status,retry_count,error_message\n' \
        > "$INVENTORY_FILE"

    local repo_list
    repo_list="$(az acr repository list --name "$ContainerRegistryName" --output tsv)"

    while IFS= read -r repo; do
        [ -z "$repo" ] && continue
        log_info "Scanning repository: $repo"

        local manifests_json
        # Note: 'az acr repository show-manifests' is deprecated in newer Azure CLI versions.
        # Alternative: az acr manifest list-metadata --name <registry> --repository <repo>
        manifests_json="$(az acr repository show-manifests \
            --name "$ContainerRegistryName" \
            --repository "$repo" \
            --detail \
            --output json 2>/dev/null || echo '[]')"

        if [ "$NoOfKeptImages" -gt 0 ]; then
            # Count-based: keep N most recent tags per repo, mark the rest Pending
            local count=0
            while IFS=$'\t' read -r tag size_bytes created_date last_updated_date; do
                [ -z "$tag" ] && continue
                if [[ "$tag" == "latest" ]] || [[ "$tag" == *"migration"* ]]; then
                    log_info "Skipping tag: $repo:$tag"
                    continue
                fi
                if [ "$count" -ge "$NoOfKeptImages" ]; then
                    printf '%s,%s,%s,%s,%s,%s,Pending,0,\n' \
                        "${repo}:${tag}" "$repo" "$tag" \
                        "${size_bytes:-0}" "${created_date}" "${last_updated_date}" \
                        >> "$INVENTORY_FILE"
                fi
                count=$((count + 1))
            done < <(echo "$manifests_json" | jq -r '
                [ .[] | . as $m | .tags[]? |
                  [ ., ($m.imageSize // 0 | tostring), ($m.createdTime // ""), ($m.lastUpdateTime // "") ]
                ] | sort_by(.[3]) | reverse | .[] | @tsv
            ' 2>/dev/null || :)
        else
            # Age-based: mark images older than NoOfDays as Pending
            # Tag naming convention assumed: <prefix>_YYYYMMDD[.revision]
            local cutoff_date
            cutoff_date="$(date -d "-${NoOfDays} days" '+%Y%m%d')"

            while IFS=$'\t' read -r tag size_bytes created_date last_updated_date; do
                [ -z "$tag" ] && continue
                if [[ "$tag" == "latest" ]] || [[ "$tag" == "migration-latest" ]]; then
                    log_info "Skipping tag: $repo:$tag"
                    continue
                fi

                local tag_date tag_date_fmt
                tag_date="$(echo "$tag" | awk -F_ '{print $NF}' | awk -F. '{print $1}')"
                if ! tag_date_fmt="$(date -d "$tag_date" '+%Y%m%d' 2>/dev/null)"; then
                    log_warn "Cannot parse date from tag '$tag' in $repo — skipping"
                    continue
                fi

                if [ "$tag_date_fmt" -lt "$cutoff_date" ]; then
                    printf '%s,%s,%s,%s,%s,%s,Pending,0,\n' \
                        "${repo}:${tag}" "$repo" "$tag" \
                        "${size_bytes:-0}" "${created_date}" "${last_updated_date}" \
                        >> "$INVENTORY_FILE"
                else
                    log_info "Skipping (within retention): $repo:$tag"
                fi
            done < <(echo "$manifests_json" | jq -r '
                [ .[] | . as $m | .tags[]? |
                  [ ., ($m.imageSize // 0 | tostring), ($m.createdTime // ""), ($m.lastUpdateTime // "") ]
                ] | .[] | @tsv
            ' 2>/dev/null || :)
        fi
    done <<< "$repo_list"

    local total
    total=$(( $(wc -l < "$INVENTORY_FILE") - 1 ))
    log_info "Inventory written: $INVENTORY_FILE ($total images pending deletion)"
}

# ─── process_inventory ────────────────────────────────────────────────────────
# Reads the inventory file and dispatches up to CONCURRENCY parallel workers.
# Skips rows already Deleted or Failed with exhausted retries.
process_inventory() {
    log_info "Starting deletion — concurrency: $CONCURRENCY"

    local active=0
    local image_name status retry_count

    while IFS=',' read -r image_name _repo _tag _size _created _updated status retry_count _err; do
        [ "$image_name" = "image_name" ] && continue
        [ "$status" = "Deleted" ] && continue
        if [ "$status" = "Failed" ] && [ "${retry_count:-0}" -ge "$MAX_RETRIES" ]; then
            log_warn "Skipping exhausted image: $image_name (retries=${retry_count:-0})"
            continue
        fi
                local tag_date tag_date_fmt
                tag_date="$(echo "$tag" | awk -F_ '{print $NF}' | awk -F. '{print $1}')"
                if ! tag_date_fmt="$(date -d "$tag_date" '+%Y%m%d' 2>/dev/null)"; then
                    log_warn "Cannot parse date from tag '$tag' in $repo — skipping"
                    continue
                fi

                if [ "$tag_date_fmt" -lt "$cutoff_date" ]; then
                    printf '%s,%s,%s,%s,%s,%s,Pending,0,\n' \
                        "${repo}:${tag}" "$repo" "$tag" \
                        "${size_bytes:-0}" "${created_date}" "${last_updated_date}" \
                        >> "$INVENTORY_FILE"
                else
                    log_info "Skipping (within retention): $repo:$tag"
                fi
            done < <(echo "$manifests_json" | jq -r '
                [ .[] | . as $m | .tags[]? |
                  [ ., ($m.imageSize // 0 | tostring), ($m.createdTime // ""), ($m.lastUpdateTime // "") ]
                ] | .[] | @tsv
            ' 2>/dev/null || :)
        fi
    done <<< "$repo_list"

    local total
    total=$(( $(wc -l < "$INVENTORY_FILE") - 1 ))
    log_info "Inventory written: $INVENTORY_FILE ($total images pending deletion)"
}

# ─── process_inventory ────────────────────────────────────────────────────────
# Reads the inventory file and dispatches up to CONCURRENCY parallel workers.
# Skips rows already Deleted or Failed with exhausted retries.
process_inventory() {
    log_info "Starting deletion — concurrency: $CONCURRENCY"

    local active=0
    local image_name status retry_count

    while IFS=',' read -r image_name _repo _tag _size _created _updated status retry_count _err; do
        [ "$image_name" = "image_name" ] && continue
        [ "$status" = "Deleted" ] && continue
        if [ "$status" = "Failed" ] && [ "${retry_count:-0}" -ge "$MAX_RETRIES" ]; then
            log_warn "Skipping exhausted image: $image_name (retries=${retry_count:-0})"
            continue
        fi

        log_info "Queueing: $image_name"
        ( delete_image_with_retry "$image_name" ) &

        active=$((active + 1))
        if [ "$active" -ge "$CONCURRENCY" ]; then
            wait -n || true
            active=$((active - 1))
        fi
    done < "$INVENTORY_FILE"

    wait || true
    log_info "All workers finished"
}

# ─── generate_report ──────────────────────────────────────────────────────────
# Parses the inventory CSV and writes reports in Markdown, JSON, and CSV formats
# to OUTPUT_DIR, then prints a human-readable summary to stdout.
generate_report() {
    log_info "Generating reports..."

    local report_base="$OUTPUT_DIR/acr-cleanup-report-${TIMESTAMP}"
    local stats
    stats="$(awk -F',' '
        NR==1 { next }
        {
            total++
            size = ($4 + 0)
            total_bytes += size
            if      ($7 == "Deleted") { deleted++;   reclaimed += size }
            else if ($7 == "Failed")  { failed++ }
            else                      { remaining++ }
        }
        END {
            print (total     + 0)
            print (deleted   + 0)
            print (failed    + 0)
            print (remaining + 0)
            print (total_bytes + 0)
            print (reclaimed   + 0)
            print (total_bytes - reclaimed + 0)
        }
    ' "$INVENTORY_FILE")"

    local total_discovered total_deleted total_failed total_remaining
    local total_bytes reclaimed_bytes remaining_bytes
    total_discovered=$(echo "$stats" | sed -n '1p')
    total_deleted=$(    echo "$stats" | sed -n '2p')
    total_failed=$(     echo "$stats" | sed -n '3p')
    total_remaining=$(  echo "$stats" | sed -n '4p')
    total_bytes=$(      echo "$stats" | sed -n '5p')
    reclaimed_bytes=$(  echo "$stats" | sed -n '6p')
    remaining_bytes=$(  echo "$stats" | sed -n '7p')

    local total_human reclaimed_human remaining_human run_date
    total_human="$(format_bytes "$total_bytes")"
    reclaimed_human="$(format_bytes "$reclaimed_bytes")"
    remaining_human="$(format_bytes "$remaining_bytes")"
    run_date="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

    # ── Markdown ──────────────────────────────────────────────────────────────
    cat > "${report_base}.md" <<MDEOF
# ACR Cleanup Report

**Registry**: \`${ContainerRegistryName}\`
**Run Date**: ${run_date}
**Inventory File**: \`${INVENTORY_FILE}\`

## Image Summary

| Metric | Count |
|--------|-------|
| Total Discovered | ${total_discovered} |
| Successfully Deleted | ${total_deleted} |
| Failed Deletions | ${total_failed} |
| Remaining | ${total_remaining} |

## Storage Summary

| Metric | Size |
|--------|------|
| Total Storage Before Cleanup | ${total_human} |
| Storage Reclaimed | ${reclaimed_human} |
| Storage Remaining | ${remaining_human} |
MDEOF
    log_info "Markdown report: ${report_base}.md"

    # ── JSON ──────────────────────────────────────────────────────────────────
    cat > "${report_base}.json" <<JSONEOF
{
  "registry": "${ContainerRegistryName}",
  "run_date": "${run_date}",
  "inventory_file": "${INVENTORY_FILE}",
  "image_summary": {
    "total_discovered": ${total_discovered},
    "total_deleted": ${total_deleted},
    "total_failed": ${total_failed},
    "total_remaining": ${total_remaining}
  },
  "storage_summary": {
    "total_bytes_before": ${total_bytes},
    "reclaimed_bytes": ${reclaimed_bytes},
    "remaining_bytes": ${remaining_bytes},
    "total_human": "${total_human}",
    "reclaimed_human": "${reclaimed_human}",
    "remaining_human": "${remaining_human}"
  }
}
JSONEOF
    log_info "JSON report: ${report_base}.json"

    # ── CSV ───────────────────────────────────────────────────────────────────
    {
        echo "metric,value"
        echo "registry,${ContainerRegistryName}"
        echo "run_date,${run_date}"
        echo "total_discovered,${total_discovered}"
        echo "total_deleted,${total_deleted}"
        echo "total_failed,${total_failed}"
        echo "total_remaining,${total_remaining}"
        echo "total_bytes_before,${total_bytes}"
        echo "reclaimed_bytes,${reclaimed_bytes}"
        echo "remaining_bytes,${remaining_bytes}"
    } > "${report_base}.csv"
    log_info "CSV report: ${report_base}.csv"

    # ── stdout summary ────────────────────────────────────────────────────────
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║                   ACR CLEANUP SUMMARY                       ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    printf "║  %-32s %-26s  ║\n" "Registry:"             "$ContainerRegistryName"
    printf "║  %-32s %-26s  ║\n" "Total Discovered:"     "$total_discovered"
    printf "║  %-32s %-26s  ║\n" "Successfully Deleted:" "$total_deleted"
    printf "║  %-32s %-26s  ║\n" "Failed:"               "$total_failed"
    printf "║  %-32s %-26s  ║\n" "Remaining:"            "$total_remaining"
    echo "╠══════════════════════════════════════════════════════════════╣"
    printf "║  %-32s %-26s  ║\n" "Storage Before:"       "$total_human"
    printf "║  %-32s %-26s  ║\n" "Storage Reclaimed:"    "$reclaimed_human"
    printf "║  %-32s %-26s  ║\n" "Storage Remaining:"    "$remaining_human"
    echo "╚══════════════════════════════════════════════════════════════╝"
    echo ""
}

# ─── Main ─────────────────────────────────────────────────────────────────────
log_info "Authenticating with Azure..."
az login --service-principal \
    -u "$ServicePrincipalClientId" \
    -p "$ServicePrincipalClientSecret" \
    --tenant "$ServicePrincipalTenant" \
    --output none

if [ -n "${SubscriptionId:-}" ]; then
    log_info "Setting subscription: $SubscriptionId"
    az account set --subscription "$SubscriptionId"
fi

collect_inventory
process_inventory
generate_report

log_info "Signing out of Azure"
        log_info "Queueing: $image_name"
        ( delete_image_with_retry "$image_name" ) &

        active=$((active + 1))
        if [ "$active" -ge "$CONCURRENCY" ]; then
            wait -n || true
            active=$((active - 1))
        fi
    done < "$INVENTORY_FILE"

    wait || true
    log_info "All workers finished"
}

# ─── generate_report ──────────────────────────────────────────────────────────
# Parses the inventory CSV and writes reports in Markdown, JSON, and CSV formats
# to OUTPUT_DIR, then prints a human-readable summary to stdout.
generate_report() {
    log_info "Generating reports..."

    local report_base="$OUTPUT_DIR/acr-cleanup-report-${TIMESTAMP}"
    local stats
    stats="$(awk -F',' '
        NR==1 { next }
        {
            total++
            size = ($4 + 0)
            total_bytes += size
            if      ($7 == "Deleted") { deleted++;   reclaimed += size }
            else if ($7 == "Failed")  { failed++ }
            else                      { remaining++ }
        }
        END {
            print (total     + 0)
            print (deleted   + 0)
            print (failed    + 0)
            print (remaining + 0)
            print (total_bytes + 0)
            print (reclaimed   + 0)
            print (total_bytes - reclaimed + 0)
        }
    ' "$INVENTORY_FILE")"

    local total_discovered total_deleted total_failed total_remaining
    local total_bytes reclaimed_bytes remaining_bytes
    total_discovered=$(echo "$stats" | sed -n '1p')
    total_deleted=$(    echo "$stats" | sed -n '2p')
    total_failed=$(     echo "$stats" | sed -n '3p')
    total_remaining=$(  echo "$stats" | sed -n '4p')
    total_bytes=$(      echo "$stats" | sed -n '5p')
    reclaimed_bytes=$(  echo "$stats" | sed -n '6p')
    remaining_bytes=$(  echo "$stats" | sed -n '7p')

    local total_human reclaimed_human remaining_human run_date
    total_human="$(format_bytes "$total_bytes")"
    reclaimed_human="$(format_bytes "$reclaimed_bytes")"
    remaining_human="$(format_bytes "$remaining_bytes")"
    run_date="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

    # ── Markdown ──────────────────────────────────────────────────────────────
    cat > "${report_base}.md" <<MDEOF
# ACR Cleanup Report

**Registry**: \`${ContainerRegistryName}\`
**Run Date**: ${run_date}
**Inventory File**: \`${INVENTORY_FILE}\`

## Image Summary

| Metric | Count |
|--------|-------|
| Total Discovered | ${total_discovered} |
| Successfully Deleted | ${total_deleted} |
| Failed Deletions | ${total_failed} |
| Remaining | ${total_remaining} |

## Storage Summary

| Metric | Size |
|--------|------|
| Total Storage Before Cleanup | ${total_human} |
| Storage Reclaimed | ${reclaimed_human} |
| Storage Remaining | ${remaining_human} |
MDEOF
    log_info "Markdown report: ${report_base}.md"

    # ── JSON ──────────────────────────────────────────────────────────────────
    cat > "${report_base}.json" <<JSONEOF
{
  "registry": "${ContainerRegistryName}",
  "run_date": "${run_date}",
  "inventory_file": "${INVENTORY_FILE}",
  "image_summary": {
    "total_discovered": ${total_discovered},
    "total_deleted": ${total_deleted},
    "total_failed": ${total_failed},
    "total_remaining": ${total_remaining}
  },
  "storage_summary": {
    "total_bytes_before": ${total_bytes},
    "reclaimed_bytes": ${reclaimed_bytes},
    "remaining_bytes": ${remaining_bytes},
    "total_human": "${total_human}",
    "reclaimed_human": "${reclaimed_human}",
    "remaining_human": "${remaining_human}"
  }
}
JSONEOF
    log_info "JSON report: ${report_base}.json"

    # ── CSV ───────────────────────────────────────────────────────────────────
    {
        echo "metric,value"
        echo "registry,${ContainerRegistryName}"
        echo "run_date,${run_date}"
        echo "total_discovered,${total_discovered}"
        echo "total_deleted,${total_deleted}"
        echo "total_failed,${total_failed}"
        echo "total_remaining,${total_remaining}"
        echo "total_bytes_before,${total_bytes}"
        echo "reclaimed_bytes,${reclaimed_bytes}"
        echo "remaining_bytes,${remaining_bytes}"
    } > "${report_base}.csv"
    log_info "CSV report: ${report_base}.csv"

    # ── stdout summary ────────────────────────────────────────────────────────
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║                   ACR CLEANUP SUMMARY                       ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    printf "║  %-32s %-26s  ║\n" "Registry:"             "$ContainerRegistryName"
    printf "║  %-32s %-26s  ║\n" "Total Discovered:"     "$total_discovered"
    printf "║  %-32s %-26s  ║\n" "Successfully Deleted:" "$total_deleted"
    printf "║  %-32s %-26s  ║\n" "Failed:"               "$total_failed"
    printf "║  %-32s %-26s  ║\n" "Remaining:"            "$total_remaining"
    echo "╠══════════════════════════════════════════════════════════════╣"
    printf "║  %-32s %-26s  ║\n" "Storage Before:"       "$total_human"
    printf "║  %-32s %-26s  ║\n" "Storage Reclaimed:"    "$reclaimed_human"
    printf "║  %-32s %-26s  ║\n" "Storage Remaining:"    "$remaining_human"
    echo "╚══════════════════════════════════════════════════════════════╝"
    echo ""
}

# ─── Main ─────────────────────────────────────────────────────────────────────
log_info "Authenticating with Azure..."
az login --service-principal \
    -u "$ServicePrincipalClientId" \
    -p "$ServicePrincipalClientSecret" \
    --tenant "$ServicePrincipalTenant" \
    --output none

if [ -n "${SubscriptionId:-}" ]; then
    log_info "Setting subscription: $SubscriptionId"
    az account set --subscription "$SubscriptionId"
fi

collect_inventory
process_inventory
generate_report

log_info "Signing out of Azure"
az logout

log_info "Script complete"
log_info "Script complete"