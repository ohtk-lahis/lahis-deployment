#!/usr/bin/env bash
# Seed Authority.case_code and optionally enable cases.number_format=district_year_sequence.
#
# Usage (on deploy host, from /opt/lahis):
#   ./scripts/apply-case-id-district-codes.sh --schema production --dry-run
#   ./scripts/apply-case-id-district-codes.sh --schema production --apply
#   ./scripts/apply-case-id-district-codes.sh --schema production --apply --enable-format
#   ./scripts/apply-case-id-district-codes.sh --schema demo --csv seeds/demo/district-case-codes.csv --apply --enable-format
#
# Defaults:
#   mode          : --dry-run (read-only; pass --apply to write)
#   enable-format : off (pass --enable-format to also set cases.number_format=district_year_sequence)
#   csv           : seeds/tot/district-case-codes.csv (or seeds/demo/district-case-codes.csv when --schema demo)
#
# Safety:
#   - Refuses to enable district_year_sequence if any unnumbered historical Cases exist
#     (run `backfill_case_numbers --schema <tenant>` first so old Cases keep YYYY-NNNNNN).
#   - Runs via `docker compose exec -T api` (zero container restarts).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

APPLY=0
ENABLE_FORMAT=0
SCHEMA=""
CSV_FILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply)
      APPLY=1
      shift
      ;;
    --dry-run)
      APPLY=0
      shift
      ;;
    --enable-format)
      ENABLE_FORMAT=1
      shift
      ;;
    --schema)
      SCHEMA="${2:?missing value for --schema}"
      shift 2
      ;;
    --csv)
      CSV_FILE="${2:?missing value for --csv}"
      shift 2
      ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "${SCHEMA}" ]]; then
  echo "ERROR: --schema <tenant> is required (e.g. production, tot, demo)" >&2
  exit 2
fi

if [[ -z "${CSV_FILE}" ]]; then
  if [[ "${SCHEMA}" == "demo" ]]; then
    CSV_FILE="${ROOT}/seeds/demo/district-case-codes.csv"
  else
    CSV_FILE="${ROOT}/seeds/tot/district-case-codes.csv"
  fi
fi

if [[ ! -f "${CSV_FILE}" ]]; then
  echo "ERROR: CSV file not found: ${CSV_FILE}" >&2
  exit 1
fi

EXPECTED_SHA256="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "${CSV_FILE}")"
CSV_B64="$(python3 -c 'import base64, sys; print(base64.b64encode(open(sys.argv[1], "rb").read()).decode("ascii"))' "${CSV_FILE}")"

echo "Mode          : $( [[ "${APPLY}" -eq 1 ]] && echo "APPLY (WRITE)" || echo "DRY-RUN (READ-ONLY)" )"
echo "Schema        : ${SCHEMA}"
echo "Enable format : $( [[ "${ENABLE_FORMAT}" -eq 1 ]] && echo "YES (district_year_sequence)" || echo "NO (codes only)" )"
echo "CSV           : ${CSV_FILE}"
echo "SHA-256       : ${EXPECTED_SHA256}"
echo "---"

docker compose exec -T \
  -e APPLY="${APPLY}" \
  -e ENABLE_FORMAT="${ENABLE_FORMAT}" \
  -e TARGET_SCHEMA="${SCHEMA}" \
  -e EXPECTED_SHA256="${EXPECTED_SHA256}" \
  -e CSV_B64="${CSV_B64}" \
  api python manage.py shell <<'PY'
import base64
import csv
import hashlib
import io
import os
import re

from django.db import transaction
from django_tenants.utils import tenant_context

from accounts.models import Authority, Configuration
from cases.models import Case
from cases.services.case_number import (
    CASE_NUMBER_FORMAT_DISTRICT_YEAR_SEQUENCE,
    CASE_NUMBER_FORMAT_KEY,
    get_case_number_format,
)
from tenants.models import Client

apply_mode = os.environ["APPLY"] == "1"
enable_format = os.environ["ENABLE_FORMAT"] == "1"
schema = os.environ["TARGET_SCHEMA"].strip()
expected_sha = os.environ["EXPECTED_SHA256"].strip()
raw_bytes = base64.b64decode(os.environ["CSV_B64"].encode("ascii"))
actual_sha = hashlib.sha256(raw_bytes).hexdigest()
if actual_sha != expected_sha:
    raise SystemExit(f"ERROR: SHA-256 mismatch after decode: {actual_sha} != {expected_sha}")

rows = list(csv.DictReader(io.StringIO(raw_bytes.decode("utf-8-sig"))))
if not rows:
    raise SystemExit("ERROR: CSV has no data rows")

# Validate CSV codes up front
seen_auth_codes = set()
seen_case_codes = set()
mapping = []
for idx, row in enumerate(rows, 2):
    auth_code = (row.get("authority_code") or "").strip()
    case_code = (row.get("case_code") or "").strip().upper()
    if not auth_code or not re.fullmatch(r"[A-Z]{3}", case_code):
        raise SystemExit(f"ERROR: invalid row {idx}: authority_code={auth_code!r} case_code={case_code!r}")
    if auth_code in seen_auth_codes:
        raise SystemExit(f"ERROR: duplicate authority_code {auth_code!r}")
    if case_code in seen_case_codes:
        raise SystemExit(f"ERROR: duplicate case_code {case_code!r}")
    seen_auth_codes.add(auth_code)
    seen_case_codes.add(case_code)
    mapping.append((auth_code, case_code))

client = Client.objects.filter(schema_name=schema).first()
if not client:
    raise SystemExit(f"ERROR: tenant schema '{schema}' not found")

with tenant_context(client):
    authorities_by_code = {
        a.code: a for a in Authority.objects.filter(code__in=seen_auth_codes)
    }
    missing = sorted(seen_auth_codes - set(authorities_by_code.keys()))
    if missing:
        raise SystemExit(f"ERROR: missing Authority.code in {schema}: {missing[:10]} (total {len(missing)})")

    to_update = []
    unchanged = 0
    for auth_code, case_code in mapping:
        auth = authorities_by_code[auth_code]
        if auth.case_code == case_code:
            unchanged += 1
        else:
            to_update.append((auth, case_code))

    unnumbered_cases = Case._base_manager.filter(number_year__isnull=True).count()
    current_format = get_case_number_format()

    if enable_format and unnumbered_cases > 0:
        raise SystemExit(
            f"ERROR: {schema} has {unnumbered_cases} unnumbered historical Cases; "
            f"run `python manage.py backfill_case_numbers --schema {schema}` before enabling {CASE_NUMBER_FORMAT_DISTRICT_YEAR_SEQUENCE}"
        )

    if not apply_mode:
        print(
            f"[DRY-RUN] {schema}: rows={len(mapping)} would_update={len(to_update)} unchanged={unchanged} "
            f"| unnumbered_cases={unnumbered_cases} | current_format={current_format}"
        )
        if enable_format:
            print(f"[DRY-RUN] {schema}: would set {CASE_NUMBER_FORMAT_KEY}={CASE_NUMBER_FORMAT_DISTRICT_YEAR_SEQUENCE}")
        raise SystemExit(0)

    with transaction.atomic():
        # Clear colliding temporary values first if swapping codes between districts
        if to_update:
            Authority.objects.filter(pk__in=[a.pk for a, _ in to_update]).update(case_code="")
            for auth, case_code in to_update:
                auth.case_code = case_code
                auth.save(update_fields=("case_code", "updated_at"))

        if enable_format:
            cfg = Configuration._base_manager.filter(key=CASE_NUMBER_FORMAT_KEY).first()
            if cfg:
                cfg.value = CASE_NUMBER_FORMAT_DISTRICT_YEAR_SEQUENCE
                cfg.deleted_at = None
                cfg.save(update_fields=("value", "deleted_at", "updated_at"))
            else:
                Configuration.objects.create(
                    key=CASE_NUMBER_FORMAT_KEY,
                    value=CASE_NUMBER_FORMAT_DISTRICT_YEAR_SEQUENCE,
                )

    # Independent readback verification
    refreshed = {
        a.code: a.case_code for a in Authority.objects.filter(code__in=seen_auth_codes)
    }
    for auth_code, case_code in mapping:
        if refreshed.get(auth_code) != case_code:
            raise SystemExit(f"ERROR: readback mismatch for {auth_code}: {refreshed.get(auth_code)!r} != {case_code!r}")
    live_format = get_case_number_format()
    if enable_format and live_format != CASE_NUMBER_FORMAT_DISTRICT_YEAR_SEQUENCE:
        raise SystemExit(f"ERROR: format readback mismatch: {live_format!r}")
    print(
        f"[APPLIED] {schema}: updated={len(to_update)} unchanged={unchanged} verified={len(mapping)} "
        f"| live_format={live_format} VERIFIED"
    )
PY
