#!/usr/bin/env python3
"""Tests for tools/sign_catalog.py. The signing test needs OpenSSL 3.5+ and is skipped otherwise."""
import glob
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import sign_catalog


def openssl_supports_slh_dsa():
    try:
        out = subprocess.run(["openssl", "list", "-signature-algorithms"], capture_output=True, text=True)
    except OSError:
        return False
    return "SLH-DSA-SHA2-128s" in out.stdout


class TestSignCatalog(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.catalog = os.path.join(self.tmp.name, "catalog.json")
        self.out = os.path.join(self.tmp.name, "catalog.sig.json")
        with open(self.catalog, "wb") as f:
            f.write(b'{"plugins":[]}')

    def tearDown(self):
        self.tmp.cleanup()

    def run_main(self, key):
        with mock.patch.dict(os.environ, {"CATALOG_SIGNING_KEY": key}):
            return sign_catalog.main(["--catalog", self.catalog, "--out", self.out])

    def test_without_a_key_nothing_is_written(self):
        self.assertEqual(self.run_main(""), 0)
        self.assertFalse(os.path.exists(self.out))

    def test_message_format(self):
        self.assertEqual(sign_catalog.signed_message("ab", 5, "k"), b"storefront-catalog-v1\nab\n5\nk")

    @unittest.skipUnless(openssl_supports_slh_dsa(), "needs OpenSSL 3.5+")
    def test_signs_the_catalog(self):
        key = subprocess.run(["openssl", "genpkey", "-algorithm", "SLH-DSA-SHA2-128s"],
                             capture_output=True, text=True, check=True).stdout
        self.assertEqual(self.run_main(key), 0)
        with open(self.out, encoding="utf-8") as f:
            doc = json.load(f)
        self.assertEqual(doc["alg"], "SLH-DSA-SHA2-128s")
        self.assertEqual(doc["key_id"], "sf-2026a")
        self.assertEqual(doc["catalog_sha256"], hashlib.sha256(b'{"plugins":[]}').hexdigest())
        self.assertEqual(len(bytes.fromhex(doc["sig"])), 7856)
        self.assertEqual(glob.glob(os.path.join(ROOT, "**", "*.pem"), recursive=True), [])

    @unittest.skipUnless(openssl_supports_slh_dsa(), "needs OpenSSL 3.5+")
    def test_a_bad_key_fails_the_build(self):
        self.assertEqual(self.run_main("not a key"), 1)
        self.assertFalse(os.path.exists(self.out))


if __name__ == "__main__":
    unittest.main()
