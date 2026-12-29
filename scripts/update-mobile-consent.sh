#!/usr/bin/env bash
# Update mobile.consent.msg across LAHIS tenant schemas from a UTF-8 HTML file.
#
# Usage (on deploy host, from /opt/lahis):
#   ./scripts/update-mobile-consent.sh --dry-run
#   ./scripts/update-mobile-consent.sh --apply
#   ./scripts/update-mobile-consent.sh --apply --schemas production,tot,demo
#   ./scripts/update-mobile-consent.sh --apply --file /opt/lahis/seeds/demo/forms/consent-message.html
#
# Defaults:
#   mode    : --dry-run (read-only inspection; pass --apply to write)
#   schemas : production,tot,demo
#   file    : seeds/demo/forms/consent-message.html
#
# Requires: running `api` container in /opt/lahis (does not restart containers).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

APPLY=0
SCHEMAS="production,tot,demo"
CONSENT_FILE="${ROOT}/seeds/demo/forms/consent-message.html"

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
    --schemas)
      SCHEMAS="${2:?missing value for --schemas}"
      shift 2
      ;;
    --file)
      CONSENT_FILE="${2:?missing value for --file}"
      shift 2
      ;;
    -h|--help)
      sed -n '2,15p' "$0"
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ ! -f "${CONSENT_FILE}" ]]; then
  echo "ERROR: consent HTML file not found: ${CONSENT_FILE}" >&2
  exit 1
fi

EXPECTED_SHA256="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "${CONSENT_FILE}")"
CONSENT_HTML_B64="$(python3 -c 'import base64, sys; print(base64.b64encode(open(sys.argv[1], "rb").read()).decode("ascii"))' "${CONSENT_FILE}")"

echo "Mode    : $( [[ "${APPLY}" -eq 1 ]] && echo "APPLY (WRITE)" || echo "DRY-RUN (READ-ONLY)" )"
echo "File    : ${CONSENT_FILE}"
echo "SHA-256 : ${EXPECTED_SHA256}"
echo "Schemas : ${SCHEMAS}"
echo "---"

docker compose exec -T \
  -e APPLY="${APPLY}" \
  -e TARGET_SCHEMAS="${SCHEMAS}" \
  -e EXPECTED_SHA256="${EXPECTED_SHA256}" \
  -e CONSENT_HTML_B64="${CONSENT_HTML_B64}" \
  api python manage.py shell <<'PY'
import base64
import hashlib
import os

from django.db import transaction
from django_tenants.utils import tenant_context

from accounts.models import Configuration
from tenants.models import Client

KEY = "mobile.consent.msg"
apply_mode = os.environ["APPLY"] == "1"
schemas = [s.strip() for s in os.environ["TARGET_SCHEMAS"].split(",") if s.strip()]
expected_sha = os.environ["EXPECTED_SHA256"].strip()
raw_bytes = base64.b64decode(os.environ["CONSENT_HTML_B64"].encode("ascii"))
actual_sha = hashlib.sha256(raw_bytes).hexdigest()
if actual_sha != expected_sha:
    raise SystemExit(f"SHA-256 mismatch after decode: {actual_sha} != {expected_sha}")
new_value = raw_bytes.decode("utf-8")

# Verify all requested tenants exist before writing anything
clients = {}
for schema in schemas:
    client = Client.objects.filter(schema_name=schema).first()
    if not client:
        raise SystemExit(f"ERROR: tenant schema '{schema}' not found")
    clients[schema] = client

for schema in schemas:
    client = clients[schema]
    with tenant_context(client):
        obj = Configuration._base_manager.filter(key=KEY).first()
        old_val = obj.value if obj else None
        old_deleted = obj.deleted_at if obj else None
        old_sha = hashlib.sha256(old_val.encode("utf-8")).hexdigest() if old_val is not None else "MISSING"
        old_len = len(old_val) if old_val is not None else 0
        already_same = (old_val == new_value and old_deleted is None)

        if not apply_mode:
            status = "UNCHANGED" if already_same else ("WOULD_CREATE" if obj is None else "WOULD_UPDATE")
            print(f"[DRY-RUN] {schema}: {status} | old_len={old_len} old_sha={old_sha[:12]} -> new_len={len(new_value)} new_sha={actual_sha[:12]}")
            continue

        with transaction.atomic():
            if obj:
                obj.value = new_value
                obj.deleted_at = None
                obj.save(update_fields=("value", "deleted_at", "updated_at"))
                action = "UNCHANGED" if already_same else "UPDATED"
            else:
                Configuration.objects.create(key=KEY, value=new_value)
                action = "CREATED"

        # Independent readback via active manager
        live_val = Configuration.get(KEY)
        live_sha = hashlib.sha256((live_val or "").encode("utf-8")).hexdigest()
        if live_sha != expected_sha:
            raise SystemExit(f"ERROR: readback mismatch on {schema}: {live_sha} != {expected_sha}")
        print(f"[APPLIED] {schema}: {action} | old_sha={old_sha[:12]} -> live_len={len(live_val)} live_sha={live_sha[:12]} VERIFIED")
PY
