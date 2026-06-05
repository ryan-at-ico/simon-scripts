#!/usr/bin/env bash
set -uo pipefail

# --- config ---
SCP_SOURCE='lnx-admin@10.57.0.19:mule_logs/gw_punchout_integrations.log'
LOG_FILE='gw_punchout_integrations.log'
EVEREST_BASE='http://10.57.0.19/everest/proxy/v1/salesdocument/retrieve'
MULE_SSH_PASS="${MULE_SSH_PASS:-}"
# --------------

DATE_FILTER=''

while [[ $# -gt 0 ]]; do
    case "$1" in
        --date)
            DATE_FILTER="$2"
            if [[ ! "$DATE_FILTER" =~ ^[0-9]{4}(-[0-9]{2}(-[0-9]{2})?)?$ ]]; then
                echo "Invalid --date format. Use YYYY, YYYY-MM, or YYYY-MM-DD." >&2
                exit 1
            fi
            shift 2
            ;;
        *) echo "Unknown argument: $1"; echo "Usage: $0 [--date YYYY|YYYY-MM|YYYY-MM-DD]" >&2; exit 1 ;;
    esac
done

if ! command -v sshpass &>/dev/null; then
    echo "Error: sshpass is not installed. Run: sudo apt install sshpass" >&2
    exit 1
fi

if [[ -z "$MULE_SSH_PASS" ]]; then
    echo "Error: MULE_SSH_PASS environment variable is not set or is blank." >&2
    exit 1
fi
export SSHPASS="$MULE_SSH_PASS"

echo "Downloading log via scp..." >&2
sshpass -e scp "$SCP_SOURCE" "$LOG_FILE"
echo "Downloaded: $LOG_FILE" >&2
[[ -n "$DATE_FILTER" ]] && echo "Date filter: $DATE_FILTER" >&2
echo "" >&2

# Parse success lines filtered by log date
declare -A so_for_po=() account_for_po=() date_for_po=()

while IFS= read -r line; do
    if [[ "$line" =~ INFO.*gwpunchout.*Everest\ SalesDocument.*generated\ for\ Simon\ PO ]]; then
        if [[ -n "$DATE_FILTER" ]] && [[ "$line" != "${DATE_FILTER}"* ]]; then
            continue
        fi
        date_str=$(echo "$line" | sed -n 's/^\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9],[0-9]*\).*/\1/p')
        account=$(echo "$line"  | sed -n 's/.*accountCode=\([^,}]*\).*/\1/p' | xargs)
        po=$(echo "$line"       | sed -n 's/.*poNumber=\([0-9][0-9]*\).*/\1/p')
        so=$(echo "$line"       | sed -n 's/.*Everest SalesDocument \([0-9][0-9]*\) generated.*/\1/p')
        if [[ -n "$po" && -n "$so" ]]; then
            so_for_po[$po]="$so"
            account_for_po[$po]="$account"
            date_for_po[$po]="$date_str"
        fi
    fi
done < "$LOG_FILE"

total=${#so_for_po[@]}

if [[ $total -eq 0 ]]; then
    echo "No successfully processed POs found${DATE_FILTER:+ for $DATE_FILTER}." >&2
    exit 0
fi

echo "Found $total successfully processed PO(s). Confirming in Everest..." >&2
echo "" >&2

# Collect results
declare -a tbl_po tbl_account tbl_date tbl_so tbl_status
i=0

for po in "${!so_for_po[@]}"; do
    so="${so_for_po[$po]}"
    printf "  Confirming PO %s → SO %s..." "$po" "$so" >&2

    response=$(curl --silent --location "${EVEREST_BASE}?eDocumentType=8&sDocumentNo=${so}")

    if [[ "$response" == *"<DocumentNo>"* ]]; then
        status="confirmed"
    elif [[ -z "$response" ]]; then
        status="no response"
    else
        status="not found"
    fi

    echo " ${status}" >&2

    tbl_po[$i]="$po"
    tbl_account[$i]="${account_for_po[$po]}"
    tbl_date[$i]="${date_for_po[$po]}"
    tbl_so[$i]="$so"
    tbl_status[$i]="$status"
    (( i++ )) || true
done

echo "" >&2

# Print markdown table to stdout
echo "| PO | Account | Date | SO | Status |"
echo "|----|---------|------|----|--------|"
for (( j=0; j<i; j++ )); do
    echo "| ${tbl_po[$j]} | ${tbl_account[$j]} | ${tbl_date[$j]} | ${tbl_so[$j]} | ${tbl_status[$j]} |"
done
