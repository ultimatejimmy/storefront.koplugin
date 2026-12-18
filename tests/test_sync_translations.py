import contextlib
import importlib.util
import io
import pathlib
import sys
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

    def test_accept_translations_keeps_only_valid_requested_replies(self):
        requested = {
            "Display": "Display",
            "Serif": "Serif",
            "Updated: %s": "Updated: %s",
            "Missing": "Missing",
        }
        reply = {
            "Display": "Display",  # plain English back
            "Serif": "Serifenschrift",
            "Updated: %s": "Aktualisiert",  # lost its %s
            "Extra": "Nicht angefragt",  # never requested
        }
        accepted, errors = sync_translations.accept_translations("de", requested, reply)
        self.assertEqual(accepted, {"Serif": "Serifenschrift"})
        self.assertEqual(len(errors), 3)

    def test_accept_translations_handles_missing_reply(self):
        accepted, errors = sync_translations.accept_translations("de", {"Serif": "Serif"}, None)
        self.assertEqual(accepted, {})
        self.assertEqual(len(errors), 1)

    def _run_sync(self, directory, reply):
        root = pathlib.Path(directory)
        languages = root / "languages"
        saved = (
            sync_translations.SOURCE_DIR,
            sync_translations.LANGUAGES_DIR,
            sync_translations.get_gemini_key,
            sync_translations.translate_all_gemini,
            sys.argv,
        )
        sync_translations.SOURCE_DIR = str(root)
        sync_translations.LANGUAGES_DIR = str(languages)
        sync_translations.get_gemini_key = lambda: "test-key"
        sync_translations.translate_all_gemini = lambda pending, names: reply(pending)
        sys.argv = ["sync_translations.py", "-m", "auto"]
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                sync_translations.sync()
        finally:
            (
                sync_translations.SOURCE_DIR,
                sync_translations.LANGUAGES_DIR,
                sync_translations.get_gemini_key,
                sync_translations.translate_all_gemini,
                sys.argv,
            ) = saved
        entries = sync_translations.parse_po(languages / "de.po")
        return {e["msgid"]: e for e in entries if e["msgid"]}

    def _write_fixture(self, directory, de_body):
        root = pathlib.Path(directory)
        (root / "languages").mkdir()
        (root / "main.lua").write_text('local a = _("Display")\nlocal b = _("Serif")\n', encoding="utf-8")
        (root / "languages" / "en.po").write_text(
            'msgid "Display"\nmsgstr "Display"\n\nmsgid "Serif"\nmsgstr "Serif"\n', encoding="utf-8"
        )
        (root / "languages" / "de.po").write_text(de_body, encoding="utf-8")

    def test_sync_keeps_english_reply_pending(self):
        english_back = lambda pending: {
            lang: dict(keys) for lang, keys in pending.items()
        }
        stale = sync_translations.get_md5("Old wording")
        with tempfile.TemporaryDirectory() as directory:
            self._write_fixture(
                directory,
                f'# en-hash: {stale}\nmsgid "Display"\nmsgstr "Display"\n\n'
                'msgid "Serif"\nmsgstr ""\n',
            )
            for _ in range(2):  # a second run must still ask again
                entries = self._run_sync(directory, english_back)
                self.assertEqual(entries["Display"]["msgstr"], "Display")
                self.assertEqual(entries["Display"]["en_hash"], stale)
                self.assertEqual(entries["Serif"]["msgstr"], "")
                pending = sync_translations.find_untranslated(
                    {"Display": "Display", "Serif": "Serif"},
                    {k: e["msgstr"] for k, e in entries.items() if e["msgstr"]},
                    {k: e["en_hash"] for k, e in entries.items()},
                )
                self.assertEqual(set(pending), {"Display", "Serif"})

    def test_sync_saves_valid_reply_with_current_hash(self):
        translated = lambda pending: {"de": {"Display": "Anzeige", "Serif": "Serifenschrift"}}
        with tempfile.TemporaryDirectory() as directory:
            self._write_fixture(directory, 'msgid "Display"\nmsgstr ""\n\nmsgid "Serif"\nmsgstr ""\n')
            entries = self._run_sync(directory, translated)
            self.assertEqual(entries["Display"]["msgstr"], "Anzeige")
            self.assertEqual(entries["Display"]["en_hash"], sync_translations.get_md5("Display"))
            self.assertEqual(entries["Serif"]["msgstr"], "Serifenschrift")

    def test_fallback_scraper_unescapes_lua_quotes(self):
        val = 'Installed plugin \\"%s\\".'
        unescaped = val.replace('\\"', '"').replace('\\\\', '\\')
        self.assertEqual(unescaped, 'Installed plugin "%s".')
        encoded = sync_translations.encode_po_string(unescaped)
        self.assertEqual(encoded, 'Installed plugin \\"%s\\".')


if __name__ == "__main__":
    unittest.main()
