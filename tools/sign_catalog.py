#!/usr/bin/env python3
"""
Signs catalog.json with SLH-DSA-SHA2-128s (FIPS 205, post-quantum) and writes
catalog.sig.json next to it. Needs OpenSSL 3.5 or later.

The private key (PEM) is read from the CATALOG_SIGNING_KEY environment variable.
Without it nothing is written, so forks and local builds still work.
"""
import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

ALGORITHM = "SLH-DSA-SHA2-128s"
SIGNATURE_BYTES = 7856


def signed_message(catalog_sha256, generated_at, key_id):
    """Must match storefront_catalog_trust.lua exactly."""
    return f"storefront-catalog-v1\n{catalog_sha256}\n{generated_at}\n{key_id}".encode("utf-8")


def sign(catalog_path, out_path, key_pem, key_id, openssl="openssl"):
    with open(catalog_path, "rb") as f:
        catalog_sha256 = hashlib.sha256(f.read()).hexdigest()
    generated_at = int(time.time())

    # Outside the repository on purpose: GitHub Pages publishes the whole folder.
    workdir = tempfile.mkdtemp(dir=os.environ.get("RUNNER_TEMP") or None)
    try:
        key, pub, msg, sig = (os.path.join(workdir, n) for n in ("key.pem", "pub.pem", "msg.bin", "sig.bin"))
        fd = os.open(key, os.O_WRONLY | os.O_CREAT, 0o600)
        with os.fdopen(fd, "w", newline="\n") as f:
            f.write(key_pem.strip() + "\n")
        with open(msg, "wb") as f:
            f.write(signed_message(catalog_sha256, generated_at, key_id))

        run = lambda *args: subprocess.run([openssl, *args], check=True, capture_output=True)
        run("pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", msg, "-out", sig)
        run("pkey", "-in", key, "-pubout", "-out", pub)
        run("pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", pub, "-in", msg, "-sigfile", sig)

        with open(sig, "rb") as f:
            signature = f.read()
    finally:
        shutil.rmtree(workdir, ignore_errors=True)

    if len(signature) != SIGNATURE_BYTES:
        raise ValueError(f"expected a {SIGNATURE_BYTES}-byte {ALGORITHM} signature, got {len(signature)}")

    document = {
        "v": 1,
        "alg": ALGORITHM,
        "key_id": key_id,
        "catalog_sha256": catalog_sha256,
        "generated_at": generated_at,
        "sig": signature.hex(),
    }
    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(document, f, separators=(",", ":"))


def main(argv=None):
    parser = argparse.ArgumentParser(description="Sign the Storefront catalog.")
    parser.add_argument("--catalog", default="catalog.json")
    parser.add_argument("--out", default="catalog.sig.json")
    parser.add_argument("--key-id", default="sf-2026a")
    parser.add_argument("--openssl", default="openssl")
    args = parser.parse_args(argv)

    key_pem = os.environ.get("CATALOG_SIGNING_KEY", "").strip()
    if not key_pem:
        print("sign_catalog: no CATALOG_SIGNING_KEY, skipping")
        return 0

    try:
        sign(args.catalog, args.out, key_pem, args.key_id, args.openssl)
    except subprocess.CalledProcessError as e:
        # stderr from OpenSSL never contains key material.
        print(f"sign_catalog: openssl failed: {e.stderr.decode(errors='replace')}", file=sys.stderr)
        return 1
    print(f"sign_catalog: wrote {args.out} (key {args.key_id})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
