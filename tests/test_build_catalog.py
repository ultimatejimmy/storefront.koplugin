#!/usr/bin/env python3
"""
tests/test_build_catalog.py

Unit tests for tools/build_catalog.py and tools/verify_catalog.py:
- RateLimitTracker bucket isolation (search vs core vs graphql)
- Pacing and retry/backoff logic
- Search query query string formatting (fork:only stars:>0)
- Validation / Integrity gate thresholds (MIN_PLUGINS, MIN_PATCHES, MIN_FONTS, MAX_DROP_RATIO)
- Atomic catalog writing
- verify_catalog.py verification rules
"""

import unittest
import os
import sys
import json
import tempfile
import shutil

# Add tools directory to path
TOOLS_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "tools"))
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

import build_catalog
import verify_catalog


class TestRateLimitTracker(unittest.TestCase):
    def test_bucket_isolation(self):
        tracker = build_catalog.RateLimitTracker()
        self.assertEqual(tracker.get_bucket("https://api.github.com/search/repositories?q=test"), "search")
        self.assertEqual(tracker.get_bucket("https://api.github.com/graphql"), "graphql")
        self.assertEqual(tracker.get_bucket("https://api.github.com/repos/user/repo/releases"), "core")

        # Simulate low search limit
        tracker.record_response("search", {"x-ratelimit-remaining": "5", "x-ratelimit-reset": "1700000000"})
        # Core has plenty of quota
        tracker.record_response("core", {"x-ratelimit-remaining": "950", "x-ratelimit-reset": "1700003600"})

        self.assertEqual(tracker.get_remaining("search"), 5)
        self.assertEqual(tracker.get_remaining("core"), 950)

        # Confirm core is completely unaffected by search bucket level
        self.assertFalse(tracker.search_failed)
        self.assertFalse(tracker.core_failed)


class TestCatalogValidation(unittest.TestCase):
    def setUp(self):
        self.healthy_catalog = {
            "version": 1,
            "generated_at": "2026-11-11T00:00:00Z",
            "stats": {"total_plugins": 660, "total_patches": 55, "total_fonts": 21},
            "plugins": [{"id": i, "name": f"plug_{i}", "latest_release": {"tag_name": "v1.0"}} for i in range(660)],
            "patches": [{"id": i, "name": f"patch_{i}", "patch_files": [{"filename": "p.lua"}]} for i in range(55)],
            "fonts": [{"id": i, "name": f"font_{i}", "download_url": "http://example.com/f.ttf"} for i in range(21)],
        }

    def test_healthy_catalog_passes(self):
        ok = build_catalog.validate_catalog(self.healthy_catalog, baseline_stats=None, search_failed=False)
        self.assertTrue(ok)

    def test_fails_if_search_failed(self):
        ok = build_catalog.validate_catalog(self.healthy_catalog, baseline_stats=None, search_failed=True)
        self.assertFalse(ok)

    def test_fails_below_min_plugins(self):
        catalog = dict(self.healthy_catalog)
        catalog["plugins"] = catalog["plugins"][:400]  # Only 400 plugins (< 650)
        ok = build_catalog.validate_catalog(catalog, baseline_stats=None, search_failed=False)
        self.assertFalse(ok)

    def test_fails_below_min_patches(self):
        catalog = dict(self.healthy_catalog)
        catalog["patches"] = catalog["patches"][:30]  # Only 30 patches (< 50)
        ok = build_catalog.validate_catalog(catalog, baseline_stats=None, search_failed=False)
        self.assertFalse(ok)

    def test_fails_below_min_fonts(self):
        catalog = dict(self.healthy_catalog)
        catalog["fonts"] = catalog["fonts"][:10]  # Only 10 fonts (< 20)
        ok = build_catalog.validate_catalog(catalog, baseline_stats=None, search_failed=False)
        self.assertFalse(ok)

    def test_fails_on_abnormal_shrink_vs_baseline(self):
        baseline = {"total_plugins": 800, "total_patches": 70, "total_fonts": 21}
        catalog = dict(self.healthy_catalog)
        # 660 plugins vs 800 baseline is a 17.5% drop (> 15% MAX_DROP_RATIO)
        ok = build_catalog.validate_catalog(catalog, baseline_stats=baseline, search_failed=False, allow_shrink=False)
        self.assertFalse(ok)

        # With allow_shrink=True it should pass
        ok_allowed = build_catalog.validate_catalog(catalog, baseline_stats=baseline, search_failed=False, allow_shrink=True)
        self.assertTrue(ok_allowed)


class TestVerifyCatalogCLI(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmpdir, ignore_errors=True)

    def test_verify_catalog_file(self):
        valid_cat = {
            "version": 1,
            "generated_at": "2026-11-11T00:00:00Z",
            "stats": {"total_plugins": 650, "total_patches": 50, "total_fonts": 20},
            "plugins": [{"id": i, "name": f"plug_{i}", "latest_release": {"tag_name": "v1.0"}} for i in range(650)],
            "patches": [{"id": i, "name": f"patch_{i}", "patch_files": [{"filename": "p.lua"}]} for i in range(50)],
            "fonts": [{"id": i, "name": f"font_{i}", "download_url": "http://example.com/f.ttf"} for i in range(20)],
        }

        minified_path = os.path.join(self.tmpdir, "catalog.min.json")
        with open(minified_path, "w", encoding="utf-8") as f:
            json.dump(valid_cat, f, separators=(",", ":"))

        # Valid minified file should pass
        self.assertTrue(verify_catalog.verify_catalog_file(minified_path, min_plugins=650, min_patches=50, min_fonts=20))

        # Multi-line non-minified file should fail
        unminified_path = os.path.join(self.tmpdir, "catalog.pretty.json")
        with open(unminified_path, "w", encoding="utf-8") as f:
            json.dump(valid_cat, f, indent=2)
        self.assertFalse(verify_catalog.verify_catalog_file(unminified_path, min_plugins=650, min_patches=50, min_fonts=20))


class TestStorefrontForkIsolation(unittest.TestCase):
    def test_storefront_and_fork_ratings_stay_isolated(self):
        ratings_data = {
            "1304319884": {"up": 102, "down": 0, "wilson": 0.96, "downloads": 120},
            "storefront.koplugin": {"up": 2, "down": 0, "wilson": 0.34, "downloads": 10},
        }
        canonical_item = {"id": 1304319884, "owner": "ultimatejimmy", "name": "storefront.koplugin", "full_name": "ultimatejimmy/storefront.koplugin"}
        fork_item = {"id": 1349827230, "owner": "xu-wentao", "name": "storefront.koplugin", "full_name": "xu-wentao/storefront.koplugin"}

        def lookup(item):
            r_id = item.get("id") or item.get("repo_id")
            full_name = item.get("full_name") or ""
            owner = item.get("owner") or ""
            name = item.get("name") or ""
            author_key = f"{owner}/{name}" if owner and name else ""
            return (
                ratings_data.get(str(r_id))
                or ratings_data.get(full_name)
                or ratings_data.get(author_key)
                or {}
            )

        self.assertEqual(lookup(canonical_item).get("up"), 102)
        self.assertEqual(lookup(fork_item).get("up", 0), 0)


class TestPatchFileFiltering(unittest.TestCase):
    """Patch repos often ship specs/tools next to the patch; only runnable patches should be offered."""

    PEPE_TREE = [
        "2-xray-story-so-far.lua",
        "spec/patch_spec.lua",
        "spec/plot_recap_spec.lua",
        "spec/spec_helper.lua",
        "tools/spec_runner.lua",
    ]

    def test_keeps_real_patches(self):
        for path in [
            "2-xray-story-so-far.lua",
            "patches/2-foo.lua",
            "patches/nested/10-bar.lua",
            "2-disabled-patch.lua.disabled",
            "Highlight Suite/2-highlight.lua",
        ]:
            self.assertTrue(build_catalog.is_installable_patch_path(path), path)

    def test_skips_dev_folders_at_any_depth(self):
        for path in [
            "spec/2-foo.lua",
            "specs/2-foo.lua",
            "test/2-foo.lua",
            "tests/2-foo.lua",
            "tools/2-foo.lua",
            "scripts/2-foo.lua",
            ".github/2-foo.lua",
            "patches/tests/2-foo.lua",
            "Tests/2-foo.lua",
        ]:
            self.assertTrue(build_catalog.is_dev_lua_path(path), path)
            self.assertFalse(build_catalog.is_installable_patch_path(path), path)

    def test_skips_dev_filenames(self):
        for path in ["2-foo_spec.lua", "2-foo_test.lua", "spec_helper.lua", "spec_runner.lua", "2-foo_spec.lua.disabled"]:
            self.assertTrue(build_catalog.is_dev_lua_path(path), path)
            self.assertFalse(build_catalog.is_installable_patch_path(path), path)

    def test_skips_files_koreader_would_not_run(self):
        # userpatch.lua only runs "<digits>-<name>.lua"
        for path in ["main.lua", "_meta.lua", "guard.lua", "readinglog-styles/fair/draw.lua", "deprecated-2-foo.lua", "2-foo.txt", "2-.lua"]:
            self.assertFalse(build_catalog.is_installable_patch_path(path), path)

    def test_dev_folder_match_is_by_segment(self):
        self.assertFalse(build_catalog.is_dev_lua_path("patches/2-testing.lua"))
        self.assertFalse(build_catalog.is_dev_lua_path("my-tools-patches/2-foo.lua"))

    def test_filter_entries_on_pepe_tree(self):
        entries = [{"path": p, "filename": os.path.basename(p)} for p in self.PEPE_TREE]
        kept = build_catalog.filter_patch_file_entries(entries)
        self.assertEqual([e["path"] for e in kept], ["2-xray-story-so-far.lua"])

    def test_filter_entries_handles_bad_input(self):
        self.assertEqual(build_catalog.filter_patch_file_entries(None), [])
        self.assertEqual(build_catalog.filter_patch_file_entries([None, "x", {}]), [])
        # Older records may only carry a filename
        self.assertEqual(len(build_catalog.filter_patch_file_entries([{"filename": "2-a.lua"}])), 1)

    def test_fetch_patch_files_filters_tree(self):
        tree = {"tree": [{"type": "blob", "path": p, "sha": "s", "size": 1} for p in self.PEPE_TREE]
                + [{"type": "tree", "path": "spec"}, {"type": "blob", "path": "patches/3-other.lua"}]}
        orig = build_catalog.make_request
        build_catalog.make_request = lambda url: tree
        try:
            files = build_catalog.fetch_patch_files("Pepe-PL", "X-Ray_Story-So-Far-Patch", "main")
        finally:
            build_catalog.make_request = orig
        self.assertEqual(sorted(f["path"] for f in files), ["2-xray-story-so-far.lua", "patches/3-other.lua"])

    def _repo_item(self):
        return {"id": 42, "name": "X-Ray_Story-So-Far-Patch", "full_name": "Pepe-PL/X-Ray_Story-So-Far-Patch",
                "owner": {"login": "Pepe-PL"}, "default_branch": "main", "pushed_at": "2026-12-01T00:00:00Z"}

    def test_cached_record_is_refiltered(self):
        existing = {"pushed_at": "2026-12-01T00:00:00Z",
                    "patch_files": [{"path": p, "filename": os.path.basename(p)} for p in self.PEPE_TREE]}
        record, from_cache = build_catalog.process_single_repo(self._repo_item(), True, existing)
        self.assertTrue(from_cache)
        self.assertEqual([f["path"] for f in record["patch_files"]], ["2-xray-story-so-far.lua"])

    def test_cached_record_with_only_dev_files_refetches(self):
        existing = {"pushed_at": "2026-12-01T00:00:00Z", "patch_files": [{"path": "spec/spec_helper.lua"}]}
        calls = []
        orig = build_catalog.fetch_patch_files
        build_catalog.fetch_patch_files = lambda o, r, b="main": calls.append(r) or []
        try:
            record, _ = build_catalog.process_single_repo(self._repo_item(), True, existing)
        finally:
            build_catalog.fetch_patch_files = orig
        self.assertEqual(calls, ["X-Ray_Story-So-Far-Patch"])
        self.assertIsNone(record)  # nothing installable anywhere -> dropped


class TestMonorepoReleaseFiltering(unittest.TestCase):
    def test_is_valid_version_tag_prefixes(self):
        self.assertTrue(build_catalog.is_valid_version_tag("26.11.20"))
        self.assertTrue(build_catalog.is_valid_version_tag("koreader-v1.0.0"))
        self.assertTrue(build_catalog.is_valid_version_tag("koplugin/26.11.20"))
        self.assertFalse(build_catalog.is_valid_version_tag("calibre-26.11.20"))
        self.assertFalse(build_catalog.is_valid_version_tag("webapp/v2026.07.10.1"))

    def test_strict_koplugin_asset_filtering(self):
        releases = [
            {"tag_name": "26.11.20.1", "assets": [{"name": "nimbus.koplugin.zip"}]},
            {"tag_name": "26.11.20", "assets": [{"name": "nimbus.koplugin.zip"}]},
            {"tag_name": "calibre-26.11.20", "assets": [{"name": "nimbus-calibre.zip"}]},
            {"tag_name": "26.11.19", "assets": [{"name": "desktop.zip"}]},
            {"tag_name": "26.11.18", "draft": True, "assets": [{"name": "nimbus.koplugin.zip"}]},
        ]
        filtered = build_catalog.filter_plugin_releases(releases)
        self.assertEqual([r["tag_name"] for r in filtered], ["26.11.20.1", "26.11.20"])

    def test_tag_filtering_when_no_koplugin_assets(self):
        releases = [
            {"tag_name": "26.11.20.1", "assets": []},
            {"tag_name": "calibre-26.11.20", "assets": []},
            {"tag_name": "26.11.20", "assets": []},
        ]
        filtered = build_catalog.filter_plugin_releases(releases)
        self.assertEqual([r["tag_name"] for r in filtered], ["26.11.20.1", "26.11.20"])

    def test_fallback_for_scoped_only_repos(self):
        releases = [
            {"tag_name": "webapp/v2026.07.10.1", "assets": []},
            {"tag_name": "webapp/v2026.07.09.1", "draft": True, "assets": []},
        ]
        filtered = build_catalog.filter_plugin_releases(releases)
        self.assertEqual([r["tag_name"] for r in filtered], ["webapp/v2026.07.10.1"])


class TestAssetDigests(unittest.TestCase):
    def _parse(self, **asset_fields):
        asset = {"name": "x.koplugin.zip", "browser_download_url": "https://example/x.zip"}
        asset.update(asset_fields)
        return build_catalog.parse_release_dict({"tag_name": "v1.0.0", "assets": [asset]})

    def test_valid_digest_is_kept_lowercased(self):
        release = self._parse(digest="SHA256:" + "A" * 64)
        self.assertEqual(release["assets"][0]["digest"], "sha256:" + "a" * 64)

    def test_missing_or_other_digest_is_omitted(self):
        self.assertNotIn("digest", self._parse()["assets"][0])
        self.assertNotIn("digest", self._parse(digest=None)["assets"][0])
        self.assertNotIn("digest", self._parse(digest="md5:abc")["assets"][0])

    def test_record_missing_digests(self):
        missing = build_catalog.record_missing_digests
        self.assertTrue(missing({"latest_release": {"assets": [{"name": "a.zip"}]}}))
        self.assertTrue(missing({"latest_prerelease": {"assets": [{"name": "a.zip"}]}}))
        self.assertFalse(missing({"latest_release": {"assets": [{"digest": "sha256:" + "a" * 64}]}}))
        self.assertFalse(missing({"latest_release": {"assets": []}}))
        self.assertFalse(missing({}))

    def test_checked_release_without_digest_is_not_refetched(self):
        self.assertFalse(build_catalog.record_missing_digests({"latest_release": self._parse()}))


if __name__ == "__main__":
    unittest.main()
