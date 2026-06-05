# Simon GW Punchout Scripts

Tools for recovering and confirming Simon punchout orders and invoices via the Mule integration log.

## Setup

All scripts require the Mule server SSH password in the environment:

```bash
export MULE_SSH_PASS='your-password-here'
```

`sshpass` must be installed (`sudo apt install sshpass`). The log is downloaded from `lnx-admin@10.57.0.19` each time a script runs.

---

## check_simon_errors.sh

Finds errored POs in the log, filters out ones that later succeeded, checks each against Everest (SQ/SO/SI), and offers to resubmit the ones with no records.

```bash
# Check all errors this year, dry run
./check_simon_errors.sh --dry-run

# Check errors from a specific month
./check_simon_errors.sh --date 2026-06

# Check errors from a specific day and actually submit
./check_simon_errors.sh --date 2026-06-04

# Save the results table to a file
./check_simon_errors.sh --date 2026-06 > results.md
```

After submission, the script offers to poll the log on an interval until each submitted PO is confirmed generated.

---

## confirm_simon_orders.sh

Finds successfully processed POs in the log (lines where Everest generated a Sales Order) and confirms each SO still exists in Everest.

```bash
# Confirm all SOs from June 2026
./confirm_simon_orders.sh --date 2026-06

# Confirm SOs from a specific day
./confirm_simon_orders.sh --date 2026-06-04

# All time, no filter
./confirm_simon_orders.sh

# Save to file
./confirm_simon_orders.sh --date 2026-06 > confirmed_orders.md
```

Output table: `PO | Account | Date | SO | Status`

---

## check_simon_invoices.sh

Finds invoices that were not submitted to GWP. Supports two modes:

**Find mode** — scans the log for invoices that were queued by the nightly batch but never produced an SFTP success line.

```bash
# Find missed invoices from June 2026, dry run
./check_simon_invoices.sh --date 2026-06 --dry-run

# Find and submit missed invoices from a specific day
./check_simon_invoices.sh --date 2026-06-04

# All time
./check_simon_invoices.sh --dry-run
```

**Input mode** — use when accounting provides specific SI numbers, or when the nightly batch never ran (Mule couldn't reach Everest, so nothing appears in the log).

```bash
# Check and submit specific SI numbers
./check_simon_invoices.sh --si 1150851,1150866,1151184,1151323

# Dry run to verify without submitting
./check_simon_invoices.sh --si 1150851,1150866 --dry-run

# Save results
./check_simon_invoices.sh --si 1150851,1150866 > invoice_results.md
```

If find mode reports no queued batches for the given date, it means the nightly query never ran — use input mode with SI numbers from accounting instead.

After submission, the script offers to poll the log until each SI is confirmed sent via SFTP.

Output table: `SI | In Everest | Status`

---

## confirm_simon_invoices.sh

Finds invoices that were successfully sent to GWP (SFTP success lines) and confirms each still exists in Everest.

```bash
# Confirm invoices sent in June 2026
./confirm_simon_invoices.sh --date 2026-06

# Confirm invoices sent on a specific day
./confirm_simon_invoices.sh --date 2026-06-04

# All time, no filter
./confirm_simon_invoices.sh

# Save to file
./confirm_simon_invoices.sh --date 2026-06 > confirmed_invoices.md
```

Output table: `SI | Date Sent | Status`

---

## Typical Workflows

**Morning PO error recovery:**
```bash
./check_simon_errors.sh --date 2026-06-05
```

**End-of-day invoice check (accounting reported missing invoices):**
```bash
./check_simon_invoices.sh --si 1150851,1150866,1151184,1151323
./confirm_simon_invoices.sh --date 2026-06-05
```

**Audit all orders and invoices for a month:**
```bash
./confirm_simon_orders.sh --date 2026-06 > june_orders.md
./confirm_simon_invoices.sh --date 2026-06 > june_invoices.md
```
