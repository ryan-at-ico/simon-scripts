#!/usr/bin/env bash
set -uo pipefail

# --- config ---
SCP_SOURCE='lnx-admin@10.57.0.19:mule_logs/gw_punchout_integrations.log'
LOG_FILE='gw_punchout_integrations.log'
EVEREST_BASE='http://10.57.0.19/everest/proxy/v1/salesdocument/list'
SUBMIT_BASE='http://10.57.0.19:8081/integration/gwp/order'
DATE_FROM="$(date +%Y)-01-01"
MULE_SSH_PASS="${MULE_SSH_PASS:-}"
# --------------

DRY_RUN=false
DATE_FILTER=''

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true; shift ;;
        --date)
            DATE_FILTER="$2"
            if [[ ! "$DATE_FILTER" =~ ^[0-9]{4}(-[0-9]{2}(-[0-9]{2})?)?$ ]]; then
                echo "Invalid --date format. Use YYYY, YYYY-MM, or YYYY-MM-DD."
                exit 1
            fi
            shift 2
            ;;
        *) echo "Unknown argument: $1"; echo "Usage: $0 [--dry-run] [--date YYYY|YYYY-MM|YYYY-MM-DD]"; exit 1 ;;
    esac
done

# Derive Everest DATE_FROM from filter (default: start of current year)
if [[ -z "$DATE_FILTER" ]]; then
    DATE_FROM="$(date +%Y)-01-01"
elif [[ "$DATE_FILTER" =~ ^[0-9]{4}$ ]]; then
    DATE_FROM="${DATE_FILTER}-01-01"
elif [[ "$DATE_FILTER" =~ ^[0-9]{4}-[0-9]{2}$ ]]; then
    DATE_FROM="${DATE_FILTER}-01"
else
    DATE_FROM="$DATE_FILTER"
fi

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
[[ -n "$DATE_FILTER" ]] && echo "Date filter: $DATE_FILTER"
echo ""

# Parse unique error entries (first occurrence per poNumber)
declare -A error_date error_account error_buyer

while IFS= read -r line; do
    if [[ "$line" =~ ERROR.*gwpunchout ]] && { [[ -z "$DATE_FILTER" ]] || [[ "$line" == "${DATE_FILTER}"* ]]; }; then
        date_str=$(echo "$line" | sed -n 's/^\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9],[0-9]*\).*/\1/p')
        account=$(echo "$line"  | sed -n 's/.*accountCode=\([^,}]*\).*/\1/p' | xargs)
        buyer=$(echo "$line"    | sed -n 's/.*buyerId=\([0-9][0-9]*\).*/\1/p')
        po=$(echo "$line"       | sed -n 's/.*poNumber=\([0-9][0-9]*\).*/\1/p')
        if [[ -n "$po" && -z "${error_date[$po]:-}" ]]; then
            error_date[$po]="$date_str"
            error_account[$po]="$account"
            error_buyer[$po]="$buyer"
        fi
    fi
done < "$LOG_FILE"

# Collect successfully processed POs
declare -A succeeded

while IFS= read -r line; do
    if [[ "$line" =~ INFO.*gwpunchout.*Everest\ SalesDocument.*generated\ for\ Simon\ PO ]]; then
        po=$(echo "$line" | sed -n 's/.*poNumber=\([0-9][0-9]*\).*/\1/p')
        [[ -n "$po" ]] && succeeded[$po]=1
    fi
done < "$LOG_FILE"

total_errors=${#error_date[@]}
total_ok=0
unprocessed_pos=()

for po in "${!error_date[@]}"; do
    if [[ -n "${succeeded[$po]:-}" ]]; then
        (( total_ok++ )) || true
    else
        unprocessed_pos+=("$po")
    fi
done

echo "Errored POs (unique):       $total_errors" >&2
echo "Later succeeded (skipping): $total_ok" >&2
echo "Still unprocessed:          ${#unprocessed_pos[@]}" >&2
$DRY_RUN && echo "(dry run — submissions will be skipped)" >&2

if [[ ${#unprocessed_pos[@]} -eq 0 ]]; then
    echo "" >&2
    echo "All errored POs were eventually processed successfully. Nothing to do." >&2
    exit 0
fi

echo "" >&2
echo "Querying Everest for ${#unprocessed_pos[@]} unprocessed PO(s)..." >&2

count_xml_results() {
    local xml="$1" tag="$2"
    echo "$xml" | grep -c "<${tag}>" 2>/dev/null || true
}

search_everest() {
    local doc_type="$1" po_col="$2" operator="$3" po_number="$4" with_date="$5"

    local date_block=""
    if [[ "$with_date" == "true" ]]; then
        date_block="
            <Operator>AND</Operator>
            <Condition>
                <Column>Date</Column>
                <Operator>ge</Operator>
                <Value>${DATE_FROM}</Value>
            </Condition>"
    fi

    curl --silent --location \
        "${EVEREST_BASE}?eDocumentType=${doc_type}" \
        --header 'Content-Type: application/xml' \
        --data "<Query>
        <RowCount>20</RowCount>
        <SelectColumns>
            <SelectColumn>${po_col}</SelectColumn>
            <SelectColumn>Date</SelectColumn>
            <SelectColumn>Amount</SelectColumn>
            <SelectColumn>Account</SelectColumn>
            <SelectColumn>Customer</SelectColumn>
        </SelectColumns>
        <Conditions>
            <Condition>
                <Column>${po_col}</Column>
                <Operator>${operator}</Operator>
                <Value>${po_number}</Value>
            </Condition>${date_block}
        </Conditions>
    </Query>"
}

# Collect results
declare -a tbl_po tbl_account tbl_buyer tbl_date tbl_sq tbl_so tbl_si tbl_status
submitted_pos=()
pending_pos=()   # POs with no Everest records, awaiting submit decision
i=0

for po in "${unprocessed_pos[@]}"; do
    printf "  Checking PO %s (%s)..." "$po" "${error_account[$po]}" >&2

    sq_xml=$(search_everest 7 'CustomerPO' 'eq' "$po" 'true')
    sq_count=$(count_xml_results "$sq_xml" 'SalesQuote')

    so_xml=$(search_everest 8 'PO' 'lk' "$po" 'false')
    so_count=$(count_xml_results "$so_xml" 'SalesOrder')

    si_xml=$(search_everest 9 'PO' 'eq' "$po" 'true')
    si_count=$(count_xml_results "$si_xml" 'SalesInvoice')

    total=$(( sq_count + so_count + si_count ))

    if [[ $total -eq 0 ]]; then
        status="pending"
        pending_pos+=("$po")
    else
        status="in system (SQ:${sq_count} SO:${so_count} SI:${si_count})"
    fi

    echo " ${status}" >&2

    tbl_po[$i]="$po"
    tbl_account[$i]="${error_account[$po]}"
    tbl_buyer[$i]="${error_buyer[$po]}"
    tbl_date[$i]="${error_date[$po]}"
    tbl_sq[$i]="$sq_count"
    tbl_so[$i]="$so_count"
    tbl_si[$i]="$si_count"
    tbl_status[$i]="$status"
    (( i++ )) || true
done

# Prompt once to submit all pending POs
if [[ ${#pending_pos[@]} -gt 0 ]] && ! $DRY_RUN; then
    echo "" >&2
    echo "The following ${#pending_pos[@]} PO(s) have no Everest records and would be resubmitted:" >&2
    for po in "${pending_pos[@]}"; do
        echo "  PO $po  (${error_account[$po]}  BuyerID: ${error_buyer[$po]})" >&2
    done
    echo "" >&2
    read -rp "Submit all ${#pending_pos[@]} PO(s)? [y/N] " ans </dev/tty
    if [[ "${ans,,}" == "y" ]]; then
        for po in "${pending_pos[@]}"; do
            printf "  Submitting PO %s..." "$po" >&2
            curl --silent --location "${SUBMIT_BASE}?buyerID=${error_buyer[$po]}&poNumber=${po}&ignoreBilling=true" > /dev/null
            echo " done" >&2
            submitted_pos+=("$po")
            for (( j=0; j<i; j++ )); do
                [[ "${tbl_po[$j]}" == "$po" ]] && tbl_status[$j]="submitted"
            done
        done
    else
        for po in "${pending_pos[@]}"; do
            for (( j=0; j<i; j++ )); do
                [[ "${tbl_po[$j]}" == "$po" ]] && tbl_status[$j]="skipped"
            done
        done
    fi
elif [[ ${#pending_pos[@]} -gt 0 ]] && $DRY_RUN; then
    for po in "${pending_pos[@]}"; do
        for (( j=0; j<i; j++ )); do
            [[ "${tbl_po[$j]}" == "$po" ]] && tbl_status[$j]="would submit"
        done
    done
fi

echo "" >&2

# Print markdown table to stdout
echo "| PO | Account | Buyer ID | Error Date | SQ | SO | SI | Status |"
echo "|----|---------|----------|------------|----|----|-----|--------|"
for (( j=0; j<i; j++ )); do
    echo "| ${tbl_po[$j]} | ${tbl_account[$j]} | ${tbl_buyer[$j]} | ${tbl_date[$j]} | ${tbl_sq[$j]} | ${tbl_so[$j]} | ${tbl_si[$j]} | ${tbl_status[$j]} |"
done

# Poll for completion of submitted POs
if [[ ${#submitted_pos[@]} -gt 0 ]] && ! $DRY_RUN; then
    echo "" >&2
    read -rp "Poll log for completion of ${#submitted_pos[@]} submitted PO(s)? [Y/n] " ans </dev/tty
    if [[ "${ans,,}" != "n" ]]; then
        read -rp "Poll interval in seconds [30]: " poll_interval </dev/tty
        poll_interval="${poll_interval:-30}"

        declare -A confirmed=()
        echo "" >&2
        echo "Polling every ${poll_interval}s — press Ctrl+C to stop." >&2

        while [[ ${#confirmed[@]} -lt ${#submitted_pos[@]} ]]; do
            sleep "$poll_interval"
            printf "  Downloading log..." >&2
            sshpass -e scp "$SCP_SOURCE" "$LOG_FILE" 2>/dev/null
            echo " done" >&2

            for po in "${submitted_pos[@]}"; do
                [[ -n "${confirmed[$po]:-}" ]] && continue
                if grep -q "poNumber=${po}.*Everest SalesDocument.*generated for Simon PO" "$LOG_FILE" 2>/dev/null; then
                    echo "  ✓ PO ${po} confirmed generated" >&2
                    confirmed[$po]=1
                    # Update status in table arrays
                    for (( j=0; j<i; j++ )); do
                        if [[ "${tbl_po[$j]}" == "$po" ]]; then
                            tbl_status[$j]="submitted - confirmed"
                        fi
                    done
                else
                    echo "  ? PO ${po} still pending..." >&2
                fi
            done
        done

        echo "" >&2
        echo "All submitted POs confirmed. Updated table:" >&2
        echo "" >&2
        echo "| PO | Account | Buyer ID | Error Date | SQ | SO | SI | Status |"
        echo "|----|---------|----------|------------|----|----|-----|--------|"
        for (( j=0; j<i; j++ )); do
            echo "| ${tbl_po[$j]} | ${tbl_account[$j]} | ${tbl_buyer[$j]} | ${tbl_date[$j]} | ${tbl_sq[$j]} | ${tbl_so[$j]} | ${tbl_si[$j]} | ${tbl_status[$j]} |"
        done
    fi
fi
