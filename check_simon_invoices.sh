#!/usr/bin/env bash
set -uo pipefail

# --- config ---
SCP_SOURCE='lnx-admin@10.57.0.19:mule_logs/gw_punchout_integrations.log'
LOG_FILE='gw_punchout_integrations.log'
EVEREST_RETRIEVE='http://10.57.0.19/everest/proxy/v1/salesdocument/retrieve'
SUBMIT_BASE='http://10.57.0.19:8081/integration/gwp/invoice'
MULE_SSH_PASS="${MULE_SSH_PASS:-}"
# --------------

DRY_RUN=false
DATE_FILTER=''
INPUT_SIS=''

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true; shift ;;
        --date)
            DATE_FILTER="$2"
            if [[ ! "$DATE_FILTER" =~ ^[0-9]{4}(-[0-9]{2}(-[0-9]{2})?)?$ ]]; then
                echo "Invalid --date format. Use YYYY, YYYY-MM, or YYYY-MM-DD." >&2
                exit 1
            fi
            shift 2
            ;;
        --si)
            INPUT_SIS="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            echo "Usage: $0 [--dry-run] [--date YYYY|YYYY-MM|YYYY-MM-DD] [--si SI1,SI2,...]" >&2
            exit 1
            ;;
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
echo "" >&2

# Build succeeded_sis set from all SFTP success lines (no date filter — look at all time)
declare -A succeeded_sis=()
while IFS= read -r line; do
    si=$(echo "$line" | sed -n "s/.*'si-\([0-9][0-9]*\)-[0-9]*.xml'.*/\1/p")
    [[ -n "$si" ]] && succeeded_sis[$si]=1
done < <(grep "Successfully wrote file 'si-" "$LOG_FILE" 2>/dev/null || true)

# Determine which SIs to check
declare -A missed_sis=()

if [[ -n "$INPUT_SIS" ]]; then
    # Input mode: user-supplied SI numbers
    echo "Mode: input  (--si)" >&2
    IFS=',' read -ra si_list <<< "$INPUT_SIS"
    for si in "${si_list[@]}"; do
        si="${si// /}"   # trim spaces
        [[ -z "$si" ]] && continue
        if [[ -n "${succeeded_sis[$si]:-}" ]]; then
            echo "  SI $si already succeeded (found in log) — skipping" >&2
        else
            missed_sis[$si]=1
        fi
    done
else
    # Find mode: scan log for queued-but-not-succeeded SIs
    echo "Mode: find${DATE_FILTER:+  (date filter: $DATE_FILTER)}" >&2
    declare -A queued_sis=()
    while IFS= read -r line; do
        if [[ -n "$DATE_FILTER" ]] && [[ "$line" != "${DATE_FILTER}"* ]]; then
            continue
        fi
        si_list_str=$(echo "$line" | sed -n 's/.*Retrieved SalesInvoice Documents: \(.*\)/\1/p')
        [[ -z "$si_list_str" ]] && continue
        IFS=',' read -ra si_arr <<< "$si_list_str"
        for si in "${si_arr[@]}"; do
            si="${si// /}"
            [[ -n "$si" && "$si" != "NA" ]] && queued_sis[$si]=1
        done
    done < <(grep "Retrieved SalesInvoice Documents:" "$LOG_FILE" 2>/dev/null || true)

    total_queued=${#queued_sis[@]}
    if [[ $total_queued -eq 0 ]]; then
        echo "" >&2
        if [[ -n "$DATE_FILTER" ]]; then
            echo "No 'Retrieved SalesInvoice Documents' lines found for ${DATE_FILTER}." >&2
            echo "This may indicate the nightly query never ran (silent failure)." >&2
            echo "If you have SI numbers from accounting, use: $0 --si SI1,SI2,..." >&2
        else
            echo "No 'Retrieved SalesInvoice Documents' lines found in the log." >&2
        fi
        exit 0
    fi

    echo "Found $total_queued queued SI(s)${DATE_FILTER:+ for $DATE_FILTER}." >&2

    for si in "${!queued_sis[@]}"; do
        if [[ -z "${succeeded_sis[$si]:-}" ]]; then
            missed_sis[$si]=1
        fi
    done

    already_ok=$(( total_queued - ${#missed_sis[@]} ))
    echo "Already succeeded (in log): $already_ok" >&2
    echo "Missed / not submitted:     ${#missed_sis[@]}" >&2
fi

echo "" >&2

if [[ ${#missed_sis[@]} -eq 0 ]]; then
    echo "All SIs accounted for. Nothing to do." >&2
    exit 0
fi

$DRY_RUN && echo "(dry run — submissions will be skipped)" >&2

echo "Checking ${#missed_sis[@]} SI(s) against Everest..." >&2
echo "" >&2

# Collect results
declare -a tbl_si tbl_everest tbl_status
declare -a pending_sis=()
declare -a submitted_sis=()
i=0

for si in "${!missed_sis[@]}"; do
    printf "  SI %s — checking Everest..." "$si" >&2

    response=$(curl --silent --location "${EVEREST_RETRIEVE}?eDocumentType=9&sDocumentNo=${si}")

    if [[ "$response" == *"<DocumentNo>"* ]]; then
        everest_status="yes"
        pending_sis+=("$si")
    elif [[ -z "$response" ]]; then
        everest_status="no response"
    else
        everest_status="not found"
    fi

    echo " $everest_status" >&2

    tbl_si[$i]="$si"
    tbl_everest[$i]="$everest_status"
    tbl_status[$i]="not submitted"
    (( i++ )) || true
done

echo "" >&2

# Prompt once to submit all pending SIs
if [[ ${#pending_sis[@]} -gt 0 ]] && ! $DRY_RUN; then
    echo "The following ${#pending_sis[@]} SI(s) exist in Everest and would be resubmitted:" >&2
    for si in "${pending_sis[@]}"; do
        echo "  SI $si" >&2
    done
    echo "" >&2
    read -rp "Submit all ${#pending_sis[@]} SI(s)? [y/N] " ans </dev/tty
    if [[ "${ans,,}" == "y" ]]; then
        for si in "${pending_sis[@]}"; do
            printf "  Submitting SI %s..." "$si" >&2
            curl --silent --location "${SUBMIT_BASE}?siNumber=${si}" > /dev/null
            echo " done" >&2
            submitted_sis+=("$si")
            for (( j=0; j<i; j++ )); do
                [[ "${tbl_si[$j]}" == "$si" ]] && tbl_status[$j]="submitted"
            done
        done
    else
        for si in "${pending_sis[@]}"; do
            for (( j=0; j<i; j++ )); do
                [[ "${tbl_si[$j]}" == "$si" ]] && tbl_status[$j]="skipped"
            done
        done
    fi
elif [[ ${#pending_sis[@]} -gt 0 ]] && $DRY_RUN; then
    for si in "${pending_sis[@]}"; do
        for (( j=0; j<i; j++ )); do
            [[ "${tbl_si[$j]}" == "$si" ]] && tbl_status[$j]="would submit"
        done
    done
fi

echo "" >&2

# Print markdown table to stdout
echo "| SI | In Everest | Status |"
echo "|----|------------|--------|"
for (( j=0; j<i; j++ )); do
    echo "| ${tbl_si[$j]} | ${tbl_everest[$j]} | ${tbl_status[$j]} |"
done

# Poll for completion of submitted SIs
if [[ ${#submitted_sis[@]} -gt 0 ]] && ! $DRY_RUN; then
    echo "" >&2
    read -rp "Poll log for completion of ${#submitted_sis[@]} submitted SI(s)? [Y/n] " ans </dev/tty
    if [[ "${ans,,}" != "n" ]]; then
        read -rp "Poll interval in seconds [30]: " poll_interval </dev/tty
        poll_interval="${poll_interval:-30}"

        declare -A confirmed=()
        echo "" >&2
        echo "Polling every ${poll_interval}s — press Ctrl+C to stop." >&2

        while [[ ${#confirmed[@]} -lt ${#submitted_sis[@]} ]]; do
            sleep "$poll_interval"
            printf "  Downloading log..." >&2
            sshpass -e scp "$SCP_SOURCE" "$LOG_FILE" 2>/dev/null
            echo " done" >&2

            for si in "${submitted_sis[@]}"; do
                [[ -n "${confirmed[$si]:-}" ]] && continue
                if grep -q "si-${si}-" "$LOG_FILE" 2>/dev/null; then
                    echo "  ✓ SI ${si} confirmed submitted" >&2
                    confirmed[$si]=1
                    for (( j=0; j<i; j++ )); do
                        [[ "${tbl_si[$j]}" == "$si" ]] && tbl_status[$j]="submitted - confirmed"
                    done
                else
                    echo "  ? SI ${si} still pending..." >&2
                fi
            done
        done

        echo "" >&2
        echo "All submitted SIs confirmed. Updated table:" >&2
        echo "" >&2
        echo "| SI | In Everest | Status |"
        echo "|----|------------|--------|"
        for (( j=0; j<i; j++ )); do
            echo "| ${tbl_si[$j]} | ${tbl_everest[$j]} | ${tbl_status[$j]} |"
        done
    fi
fi
