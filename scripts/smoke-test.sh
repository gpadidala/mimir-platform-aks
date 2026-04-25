#!/usr/bin/env bash
# ============================================================================
#  smoke-test.sh — end-to-end remote_write + query round-trip through gateway.
#  Pushes N samples of metric `smoke_test_total` for tenant=smoke-test, queries
#  them back via PromQL `count()`, asserts the count matches.
#
#  Dependencies:
#    - curl, jq, python3
#    - Python packages: snappy + google.protobuf (installed automatically in
#      an ephemeral venv; no system-wide changes).
#
#  Usage:
#    scripts/smoke-test.sh <cluster-name>
#    scripts/smoke-test.sh --dry-run
#
#  Env overrides:
#    TENANT      (default: smoke-test)
#    SAMPLES     (default: 1000)
#    WRITE_URL   (default: https://mimir-write.<cluster>.mimir.internal/api/v1/push)
#    READ_URL    (default: https://mimir-read.<cluster>.mimir.internal/prometheus/api/v1/query)
# ============================================================================
set -euo pipefail

CLUSTER="${1:-}"
DRY_RUN=0
if [[ "${CLUSTER}" == "--dry-run" ]]; then
  DRY_RUN=1
  CLUSTER="dry-run"
fi
if [[ -z "${CLUSTER}" ]]; then
  echo "usage: $0 <cluster-name>" >&2
  exit 2
fi

TENANT="${TENANT:-smoke-test}"
SAMPLES="${SAMPLES:-1000}"
WRITE_URL="${WRITE_URL:-https://mimir-write.${CLUSTER}.mimir.internal/api/v1/push}"
READ_URL="${READ_URL:-https://mimir-read.${CLUSTER}.mimir.internal/prometheus/api/v1/query}"

log() { printf "\033[1;34m[smoke]\033[0m %s\n" "$*"; }

if (( DRY_RUN )); then
  log "DRY RUN — verifying dependencies only"
  for bin in curl jq python3; do
    command -v "${bin}" >/dev/null || { echo "missing: ${bin}" >&2; exit 1; }
  done
  log "OK (dry run)"
  exit 0
fi

for bin in curl jq python3; do
  command -v "${bin}" >/dev/null || { echo "missing: ${bin}" >&2; exit 1; }
done

# Ephemeral venv for the protobuf + snappy deps.
VENV=$(mktemp -d)
trap 'rm -rf "${VENV}"' EXIT
python3 -m venv "${VENV}"
# shellcheck disable=SC1091
source "${VENV}/bin/activate"
pip install --quiet --disable-pip-version-check python-snappy protobuf >/dev/null

NOW_MS=$(date +%s)000
PAYLOAD=$(mktemp)

log "Building ${SAMPLES}-sample Snappy+protobuf remote_write payload"

python3 - "${PAYLOAD}" "${SAMPLES}" "${NOW_MS}" "${CLUSTER}" <<'PY'
# Minimal Prometheus remote_write producer. We inline the two .proto messages
# (Sample, TimeSeries, WriteRequest) as a hand-rolled encoder to avoid pulling
# in the full prometheus_pb2 generated file.
import sys, struct, snappy

out_path, n, now_ms, cluster = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]

# protobuf wire helpers
def _tag(field, wire): return (field << 3) | wire
def _varint(x):
    b = b""
    while True:
        to_write = x & 0x7f
        x >>= 7
        if x:
            b += bytes([to_write | 0x80])
        else:
            b += bytes([to_write])
            return b
def _string(field, s):
    data = s.encode()
    return bytes([_tag(field, 2)]) + _varint(len(data)) + data
def _embedded(field, inner):
    return bytes([_tag(field, 2)]) + _varint(len(inner)) + inner
def _double(field, v):
    return bytes([_tag(field, 1)]) + struct.pack("<d", v)
def _int64(field, v):
    return bytes([_tag(field, 0)]) + _varint(v)

def label(name, value):
    # Label { string name = 1; string value = 2; }
    return _string(1, name) + _string(2, value)

def sample(value, ts_ms):
    # Sample { double value = 1; int64 timestamp = 2; }
    return _double(1, value) + _int64(2, ts_ms)

def timeseries(labels, samples):
    # TimeSeries { repeated Label labels = 1; repeated Sample samples = 2; }
    body = b""
    for lbl in labels:
        body += _embedded(1, lbl)
    for s in samples:
        body += _embedded(2, s)
    return body

# Build N time-series, one per index, to simulate ~N active series.
ts_blocks = []
for i in range(n):
    lbls = [
        label("__name__", "smoke_test_total"),
        label("job",      "smoke"),
        label("cluster",  cluster),
        label("i",        str(i)),
    ]
    smp = [sample(float(i), now_ms + i)]
    ts_blocks.append(timeseries(lbls, smp))

# WriteRequest { repeated TimeSeries timeseries = 1; }
body = b""
for tsb in ts_blocks:
    body += _embedded(1, tsb)

compressed = snappy.compress(body)
open(out_path, "wb").write(compressed)
print(f"payload: {len(body)} raw / {len(compressed)} snappy bytes, {n} series", flush=True)
PY

log "Pushing to ${WRITE_URL}"

HTTP=$(curl -sS -o /tmp/smoke-push.log -w "%{http_code}" \
  -H "Content-Type: application/x-protobuf" \
  -H "Content-Encoding: snappy" \
  -H "X-Prometheus-Remote-Write-Version: 0.1.0" \
  -H "X-Scope-OrgID: ${TENANT}" \
  --data-binary "@${PAYLOAD}" \
  "${WRITE_URL}")
rm -f "${PAYLOAD}"

if [[ "${HTTP}" -ge 300 ]]; then
  echo "push failed (${HTTP}):"; cat /tmp/smoke-push.log
  exit 1
fi
log "Push ok (HTTP ${HTTP}). Waiting 10s before query..."
sleep 10

# Instant query: count the series we just pushed.
RESP=$(curl -sS \
  -H "X-Scope-OrgID: ${TENANT}" \
  --data-urlencode "query=count(smoke_test_total{job=\"smoke\",cluster=\"${CLUSTER}\"})" \
  "${READ_URL}")
COUNT=$(echo "${RESP}" | jq -r '.data.result[0].value[1] // "0" | tonumber')

log "Query returned count=${COUNT} (expected ${SAMPLES})"
if [[ "${COUNT}" -lt "${SAMPLES}" ]]; then
  echo "FAILED — expected ${SAMPLES}, got ${COUNT}" >&2
  echo "raw response: ${RESP}" >&2
  exit 1
fi
log "OK"
