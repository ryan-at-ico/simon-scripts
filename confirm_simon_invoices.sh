#!/usr/bin/env bash
set -uo pipefail

# --- config ---
SCP_SOURCE='lnx-admin@10.57.0.19:mule_logs/gw_punchout_integrations.log'
LOG_FILE='gw_punchout_integrations.log'
EVEREST_RETRIEVE='http://10.57.0.19/everest/proxy/v1/salesdocument/retrieve'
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
        *) echo "Unknown argument: $1" >&2; echo "Usage: $0 [--date YYYY|YYYY-MM|YYYY-MM-DD]" >&2; exit 1 ;;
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

# Parse SFTP success lines filtered by log date
declare -A date_for_si=()

while IFS= read -r line; do
    if [[ -n "$DATE_FILTER" ]] && [[ "$line" != "${DATE_FILTER}"* ]]; then
        continue
    fi
    si=$(echo "$line" | sed -n "s/.*'si-\([0-9][0-9]*\)-[0-9]*.xml'.*/\1/p")
    [[ -z "$si" ]] && continue
    date_str=$(echo "$line" | sed -n 's/^\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9],[0-9]*\).*/\1/p')
    date_for_si[$si]="$date_str"
done < <(grep "Successfully wrote file 'si-" "$LOG_FILE" 2>/dev/null || true)

total=${#date_for_si[@]}

if [[ $total -eq 0 ]]; then
    echo "No sent invoices found${DATE_FILTER:+ for $DATE_FILTER}." >&2
    exit 0
fi

echo "Found $total sent invoice(s). Confirming in Everest..." >&2
echo "" >&2

# Collect results
declare -a tbl_si tbl_date tbl_status
i=0

for si in "${!date_for_si[@]}"; do
    printf "  Confirming SI %s..." "$si" >&2

    response=$(curl --silent --location "${EVEREST_RETRIEVE}?eDocumentType=9&sDocumentNo=${si}")

    if [[ "$response" == *"<DocumentNo>"* ]]; then
        status="confirmed"
    elif [[ -z "$response" ]]; then
        status="no response"
    else
        status="not found"
    fi

    echo " ${status}" >&2

    tbl_si[$i]="$si"
    tbl_date[$i]="${date_for_si[$si]}"
    tbl_status[$i]="$status"
    (( i++ )) || true
done

echo "" >&2

# Print markdown table to stdout
echo "| SI | Date Sent | Status |"
echo "|----|-----------|--------|"
for (( j=0; j<i; j++ )); do
    echo "| ${tbl_si[$j]} | ${tbl_date[$j]} | ${tbl_status[$j]} |"
done
