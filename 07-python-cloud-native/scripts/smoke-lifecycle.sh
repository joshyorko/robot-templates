#!/usr/bin/env bash
# Producer -> loopback provider -> fresh online home -> offline .rcca import.
# Run from any directory. Requires Bash, jq and RCC v18.20.0 or newer.
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."

for tool in rcc jq openssl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "Missing $tool" >&2; exit 2; }
done
backend="${RCC_PROVIDER_BACKEND:-filesystem}"
case "$backend" in
  filesystem|journal) ;;
  *) echo "RCC_PROVIDER_BACKEND must be filesystem or journal" >&2; exit 2 ;;
esac
root="$(mktemp -d "${TMPDIR:-/tmp}/rcc-lifecycle.XXXXXX")"
source_root="$PWD"
producer="$root/producer"
online="$root/online-worker"
offline="$root/offline-worker"
trust="$root/detached-trust"
mkdir -p "$producer" "$online" "$offline" "$trust"
server_pid=""
stop_server() {
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
  fi
}
cleanup() {
  stop_server
  rm -f -- "$root/key.pem" "$root/seed" "$root/public.der"
}
trap cleanup EXIT
export RCC_HOLOTREE_MODE=private
export ROBOCORP_HOME="$producer"

echo "[1/9] Execute source task using RCC"
rcc run -r robot.yaml -t RunTask --silent
test -s output/cloud-native-smoke.json

echo "[2/9] Start self-hosted loopback provider ($backend)"
rcc cache serve --listen 127.0.0.1:0 --backend "$backend" --json \
  > "$root/provider-start.json" 2> "$root/provider-stderr.log" &
server_pid="$!"
for _ in $(seq 1 100); do
  if jq -er '.url' "$root/provider-start.json" >/dev/null 2>&1; then break; fi
  if ! kill -0 "$server_pid" 2>/dev/null; then
    cat "$root/provider-stderr.log" >&2
    echo "Provider exited before startup" >&2
    exit 1
  fi
  sleep 0.1
done
provider_url="$(jq -er '.url | select(startswith("http://127.0.0.1:"))' "$root/provider-start.json")"
rcc provider add local-demo --type http --url "$provider_url" --json > "$root/producer-provider.json"
rcc provider test local-demo --json > "$root/provider-test.json"

echo "[3/9] Publish a signed Rattler environment and detached trust metadata"
openssl genpkey -algorithm ED25519 -out "$root/key.pem"
openssl pkey -in "$root/key.pem" -outform DER | tail -c 32 > "$root/seed"
openssl pkey -in "$root/key.pem" -pubout -outform DER > "$root/public.der"
python3 - "$root" <<'KEY'
from base64 import b64encode
from pathlib import Path
import sys
import json

root = Path(sys.argv[1])
key = (root / "public.der").read_bytes()
assert key[:12].hex() == "302a300506032b6570032100" and len(key) == 44
(root / "roots.json").write_text(json.dumps({"lifecycle-demo": b64encode(key[-32:]).decode().rstrip("=")}, separators=(",", ":")))
KEY
rcc env publish --robot clean-room-robot.yaml --provider local-demo \
  --trust-carrier "$trust" --trust-carrier-type filesystem \
  --signing-key "$root/seed" --signing-key-id lifecycle-demo --json > "$root/publish.json"
digest="$(jq -er '.artifactDigest | select(test("^sha256:[0-9a-f]{64}$"))' "$root/publish.json")"
rm -f -- "$root/key.pem" "$root/seed" "$root/public.der"
python3 -m cleanroom.metadata "$(command -v rcc)" "$root" "$trust" "$digest"
metadata_args=(--metadata-trust-roots "$root/metadata-roots.json")
trust_args=(--trust-carrier "$trust" --trust-carrier-type filesystem --trust-roots "$root/roots.json" "${metadata_args[@]}" --metadata-state "$root/online-metadata" --strict-remote)
python3 -m redactor.corpus --output "$root/corpus" --count 1
redact='import sys; sys.path.insert(0, sys.argv[1]); from redactor.engine import redact_document; redact_document(sys.argv[2], sys.argv[3], "doc-0001")'

echo "[4/9] Export .rcca immutable offline archive"
rcc env export --artifact "$digest" --provider local-demo \
  --output "$root/environment.rcca" > "$root/export.json"
test -s "$root/environment.rcca"

echo "[5/9] Strict trust rejects an untrusted signer"
export ROBOCORP_HOME="$online"
rcc provider add local-demo --type http --url "$provider_url" --json > "$root/online-provider.json"
jq -c 'with_entries(.key = "wrong-signer")' "$root/roots.json" > "$root/wrong-roots.json"
if rcc env acquire --artifact "$digest" --provider local-demo \
  --trust-carrier "$trust" --trust-carrier-type filesystem \
  --trust-roots "$root/wrong-roots.json" "${metadata_args[@]}" --metadata-state "$root/negative-metadata" --strict-remote --json > "$root/strict-rejection.log" 2>&1; then
  echo "FAIL: strict-remote accepted an untrusted signer" >&2
  exit 1
fi

grep -F unknown-signer "$root/strict-rejection.log"
echo "[6/9] Acquire into online worker and run a leased interpreter"
rcc env acquire --artifact "$digest" --provider local-demo \
  "${trust_args[@]}" --json > "$root/online-acquire.json"
jq -e --arg d "$digest" '.artifactDigest == $d and (.materializationId | length > 0)' \
  "$root/online-acquire.json" >/dev/null
rcc env exec --artifact "$digest" --provider local-demo \
  "${trust_args[@]}" --inherit-streams --receipt-file "$root/online-exec.json" \
  -- python -c "$redact" "$source_root" "$root/corpus" "$root/online-output"
jq -e --arg d "$digest" \
  '.artifactDigest == $d and .status == "completed" and .exitCode == 0 and (.leaseId | length > 0)' \
  "$root/online-exec.json" >/dev/null
rcc env lifecycle inspect --artifact "$digest" --json > "$root/online-lifecycle.json"

echo "[7/9] Kill provider and verify warm reuse with same trust carrier"
stop_server
rcc env acquire --artifact "$digest" --provider local-demo \
  "${trust_args[@]}" --json > "$root/warm-acquire.json"
jq -e --arg d "$digest" '.artifactDigest == $d' "$root/warm-acquire.json" >/dev/null

echo "[8/9] Third home: import .rcca without provider"
export ROBOCORP_HOME="$offline"
trust_args=(--trust-carrier "$trust" --trust-carrier-type filesystem --trust-roots "$root/roots.json"
  "${metadata_args[@]}" --metadata-state "$root/offline-metadata" --strict-remote)
rcc env acquire --archive "$root/environment.rcca" \
  "${trust_args[@]}" --json > "$root/offline-acquire.json"
jq -e --arg d "$digest" '.artifactDigest == $d' "$root/offline-acquire.json" >/dev/null

echo "[9/9] Execute from imported artifact with no provider"
rcc env exec --artifact "$digest" \
  "${trust_args[@]}" --json -- python -c "$redact" "$source_root" "$root/corpus" "$root/offline-output" \
  > "$root/offline-exec.json"
jq -e --arg d "$digest" \
  '.artifactDigest == $d and .status == "completed" and .exitCode == 0' \
  "$root/offline-exec.json" >/dev/null
expected="$(jq -r '.documents[0].expected_text' "$root/corpus/corpus.json")"
test "$(cat "$root/online-output/doc-0001.txt")" = "$expected"
for extension in png txt json; do
  cmp "$root/online-output/doc-0001.$extension" "$root/offline-output/doc-0001.$extension"
done
jq -e '[.redactions[].kind] | sort == ["email","phone","ssn"]' "$root/online-output/doc-0001.json" >/dev/null
echo "PASS: source -> publish -> strict refusal -> leased exec -> warm reuse -> .rcca offline"
echo "Artifact: $digest"
echo "Evidence and environment.rcca: $root"
