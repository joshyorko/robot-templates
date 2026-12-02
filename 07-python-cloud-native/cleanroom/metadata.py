"""Seal synthetic deployment metadata using a separate ephemeral authority."""

import base64
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def seal(binary, root, carrier, digest):
    root, carrier = Path(root), Path(carrier)
    attachments = carrier / "sha256" / digest.split(":", 1)[1]
    now = datetime.now(timezone.utc).replace(microsecond=0)
    start = (now - timedelta(minutes=2)).isoformat().replace("+00:00", "Z")
    end = (now + timedelta(hours=23)).isoformat().replace("+00:00", "Z")
    key_id = "demo-metadata"
    scope = "synthetic-clean-room"
    with tempfile.TemporaryDirectory(dir=root) as private:
        key = Path(private) / "key.pem"
        seed = Path(private) / "seed"
        subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", key], check=True)
        secret = subprocess.check_output(["openssl", "pkey", "-in", key, "-outform", "DER"])
        public = subprocess.check_output(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"])
        if secret[:-32].hex() != "302e020100300506032b657004220420" or public[:-32].hex() != "302a300506032b6570032100":
            raise ValueError("Unexpected OpenSSL Ed25519 key encoding")
        seed.write_bytes(secret[-32:])
        revocations = Path(private) / "revocations.json"
        revocations.write_text("[]")
        subprocess.run([
            binary, "env", "trust", "sign-metadata", "--artifact", digest,
            "--scope", scope, "--sequence", "1", "--metadata-key-id", key_id,
            "--metadata-signing-key", seed, "--issued-at", start, "--expires-at", end,
            "--provenance", attachments / "provenance.json", "--sbom", attachments / "sbom.json",
            "--revocations", revocations, "--output", attachments / "metadata.json",
        ], check=True)
    roots = {"schemaVersion": 2, "scope": scope, "minimumSequence": 1, "keys": {
        key_id: {"publicKey": base64.b64encode(public[-32:]).decode().rstrip("="),
                 "notBefore": start, "notAfter": end}}}
    (root / "metadata-roots.json").write_text(json.dumps(roots, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    seal(*sys.argv[1:])
