import importlib.util
import pathlib
import tempfile
import unittest


SCRIPT_PATH = pathlib.Path(__file__).parents[1] / "tools" / "sync_translations.py"
SPEC = importlib.util.spec_from_file_location("sync_translations", SCRIPT_PATH)
sync_translations = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sync_translations)


class SyncTranslationTests(unittest.TestCase):
    def test_po_round_trip_is_byte_stable(self):
        translations = {
            "msg_installed_plugin": 'A(z) "%s" bővítmény telepítve.',
        }
        en_final = {
            "msg_installed_plugin": 'Installed plugin "%s".',
        }
        with tempfile.TemporaryDirectory(dir=SCRIPT_PATH.parent) as directory:
            path = pathlib.Path(directory) / "hu.po"
            sync_translations.save_po(
                path, "Hungarian", "hu", translations.keys(), translations, {}, en_final
            )
            first = path.read_bytes()
            parsed = {
                entry["msgid"]: entry["msgstr"]
                for entry in sync_translations.parse_po(path)
                if entry["msgid"]
            }
            sync_translations.save_po(
                path, "Hungarian", "hu", parsed.keys(), parsed, {}, en_final
            )
            self.assertEqual(first, path.read_bytes())

    def test_provider_validation_rejects_english_fallback(self):
        requested = {
            "msg_installed_plugin": 'Installed plugin "%s".',
        }
        errors = sync_translations.validate_translations(
            "hu", requested, {"msg_installed_plugin": 'Installed plugin "%s".'}
        )
        self.assertTrue(errors)

    def test_provider_validation_rejects_changed_format_specifier(self):
        requested = {
            "msg_installed_plugin_version": 'Installed plugin "%s" (version %s).',
        }
        errors = sync_translations.validate_translations(
            "hu",
            requested,
            {"msg_installed_plugin_version": 'A bővítmény telepítve (%s verzió).'},
        )
        self.assertTrue(errors)

    def test_deliberate_english_kept_when_hash_matches(self):
        en_final = {"Blueprints": "Blueprints"}
        existing = {"Blueprints": "Blueprints"}
        hashes = {"Blueprints": sync_translations.get_md5("Blueprints")}
        self.assertEqual(
            sync_translations.find_untranslated(en_final, existing, hashes), {}
        )

    def test_english_copy_retranslated_when_hash_missing_or_stale(self):
        en_final = {"Display": "Display"}
        existing = {"Display": "Display"}
        for hashes in ({}, {"Display": None}, {"Display": sync_translations.get_md5("Old")}):
            self.assertEqual(
                sync_translations.find_untranslated(en_final, existing, hashes),
                {"Display": "Display"},
            )

    def test_empty_translation_always_requested(self):
        en_final = {"Serif": "Serif"}
        hashes = {"Serif": sync_translations.get_md5("Serif")}
        self.assertEqual(
            sync_translations.find_untranslated(en_final, {}, hashes),
            {"Serif": "Serif"},
        )

    def test_real_translation_never_requested(self):
        en_final = {"Serif": "Serif"}
        self.assertEqual(
            sync_translations.find_untranslated(en_final, {"Serif": "Serifa"}, {}), {}
        )

    def test_fallback_scraper_unescapes_lua_quotes(self):
        val = 'Installed plugin \\"%s\\".'
        unescaped = val.replace('\\"', '"').replace('\\\\', '\\')
        self.assertEqual(unescaped, 'Installed plugin "%s".')
        encoded = sync_translations.encode_po_string(unescaped)
        self.assertEqual(encoded, 'Installed plugin \\"%s\\".')


if __name__ == "__main__":
    unittest.main()
