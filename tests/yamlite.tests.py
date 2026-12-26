"""Tests for yamlite.py: the YAML subset the repo's configs use, JSON
compatibility, error reporting and the --to-json CLI.

Run standalone:  python tests/yamlite.tests.py
(The repo's Pester runner picks it up through tests/yamlite.tests.ps1.)
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import yamlite


def strict(a, b):
    """Equality that also checks types — in Python 1 == True, so bool vs int matters."""
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(strict(a[k], b[k]) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(strict(x, y) for x, y in zip(a, b))
    return type(a) is type(b) and a == b


class ScalarTests(unittest.TestCase):
    def test_types(self):
        got = yamlite.parse("model: q2_0\nport: 18080\nspec-min-p: 0.5\n"
                            "noTui: true\nyes: false\nneg: -3\nexp: 1e3\n"
                            "nothing: ~\nempty:\nlisten: 192.168.1.11\nctx: 256k\n")
        self.assertEqual(got["model"], "q2_0")
        self.assertEqual(got["port"], 18080)
        self.assertIsInstance(got["port"], int)
        self.assertEqual(got["spec-min-p"], 0.5)
        self.assertIsInstance(got["spec-min-p"], float)
        self.assertIs(got["noTui"], True)
        self.assertIs(got["yes"], False)
        self.assertEqual(got["neg"], -3)
        self.assertEqual(got["exp"], 1000.0)
        self.assertIsNone(got["nothing"])
        self.assertIsNone(got["empty"])
        self.assertEqual(got["listen"], "192.168.1.11")     # not a number: two dots
        self.assertEqual(got["ctx"], "256k")

    def test_yes_no_on_off_stay_strings(self):
        # mtp: "on" must never become a boolean
        self.assertEqual(yamlite.parse("mtp: on\nx: no\ny: off\nz: yes\n"),
                         {"mtp": "on", "x": "no", "y": "off", "z": "yes"})

    def test_bool_case_variants(self):
        self.assertEqual(yamlite.parse("a: True\nb: FALSE\n"), {"a": True, "b": False})

    def test_quoted_number_stays_string(self):
        self.assertEqual(yamlite.parse("sd_cpp: '2988060'\n")["sd_cpp"], "2988060")


class QuotedTests(unittest.TestCase):
    def test_single_quoted_is_literal(self):
        got = yamlite.parse(r"exe: 'D:\git\Strata\terminal\engine-image\sd-cli.exe'" + "\n")
        self.assertEqual(got["exe"], r"D:\git\Strata\terminal\engine-image\sd-cli.exe")

    def test_single_quote_escape(self):
        self.assertEqual(yamlite.parse("x: 'it''s'\n")["x"], "it's")

    def test_double_quoted_escapes(self):
        got = yamlite.parse('x: "a\\tb\\"c\\\\d\\u0041"\n')
        self.assertEqual(got["x"], "a\tb\"c\\dA")

    def test_empty_string(self):
        self.assertEqual(yamlite.parse("x: ''\ny: \"\"\n"), {"x": "", "y": ""})

    def test_hash_inside_quotes(self):
        got = yamlite.parse("x: 'a # b'  # real comment\ny: \"c#d\"\n")
        self.assertEqual(got, {"x": "a # b", "y": "c#d"})


class CommentTests(unittest.TestCase):
    def test_comments(self):
        doc = "# leading comment\nmodel: q2_0  # trailing\n\n# another\ncontext: 256k\n"
        self.assertEqual(yamlite.parse(doc), {"model": "q2_0", "context": "256k"})

    def test_hash_without_space_is_part_of_scalar(self):
        self.assertEqual(yamlite.parse("x: va#lue\n")["x"], "va#lue")


class StructureTests(unittest.TestCase):
    def test_nested_mappings_and_flow_list(self):
        got = yamlite.parse("env:\n"
                            "  STRATA_ENGINE_BACKEND: hip-rdna2\n"
                            "  STRATA_RDNA2_PERF: '0'\n"
                            "images:\n"
                            "  backend: vulkan\n"
                            "  args: ['--diffusion-fa', '0.25']\n"
                            "  gpu: 0\n")
        self.assertEqual(got["env"], {"STRATA_ENGINE_BACKEND": "hip-rdna2", "STRATA_RDNA2_PERF": "0"})
        self.assertEqual(got["images"]["backend"], "vulkan")
        self.assertEqual(got["images"]["args"], ["--diffusion-fa", "0.25"])
        self.assertEqual(got["images"]["gpu"], 0)

    def test_block_sequence(self):
        self.assertEqual(yamlite.parse("args:\n  - a\n  - b\n")["args"], ["a", "b"])

    def test_null_value(self):
        self.assertEqual(yamlite.parse("a:\nb: 1\n"), {"a": None, "b": 1})

    def test_deep_nesting(self):
        self.assertEqual(yamlite.parse("a:\n  b:\n    c: 1\n"), {"a": {"b": {"c": 1}}})

    def test_document_marker_ignored(self):
        self.assertEqual(yamlite.parse("---\na: 1\n"), {"a": 1})


class JsonCompatibilityTests(unittest.TestCase):
    def test_json_parses_identically(self):
        cfg = {"model": "q2_0", "port": 8080, "noTui": True, "spec-min-p": 0.5,
               "env": {"A": "alpha"}, "images": {"args": ["--diffusion-fa", "0.25"], "gpu": 0},
               "nothing": None, "listen": "192.168.1.11"}
        text = json.dumps(cfg, indent=2)
        self.assertTrue(strict(yamlite.parse(text), json.loads(text)))

    def test_windows_paths_in_json(self):
        cfg = {"exe": "D:\\git\\Strata\\terminal\\engine-image\\sd-cli.exe"}
        self.assertEqual(yamlite.parse(json.dumps(cfg)), cfg)


class ErrorTests(unittest.TestCase):
    def bad(self, text):
        with self.assertRaises(yamlite.YamlError):
            yamlite.parse(text)

    def test_unterminated_quote(self):
        self.bad("x: 'abc\n")

    def test_unterminated_flow(self):
        self.bad("args: ['a', 'b'\n")

    def test_tab_indent(self):
        self.bad("a:\n\tb: 1\n")

    def test_inconsistent_indent(self):
        self.bad("a:\n    b: 1\n  c: 2\n")

    def test_missing_colon(self):
        self.bad("just a line\n")

    def test_indented_top_level(self):
        self.bad("  a: 1\n")

    def test_error_names_the_line(self):
        try:
            yamlite.parse("a: 1\nb: 'x\n")
            self.fail("no error raised")
        except yamlite.YamlError as e:
            self.assertIn("line 2", str(e))


class CliTests(unittest.TestCase):
    def run_cli(self, *args):
        return subprocess.run([sys.executable, str(ROOT / "yamlite.py"), *args],
                              capture_output=True, text=True)

    def test_to_json(self):
        with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False, encoding="utf-8") as f:
            f.write("model: q2_0\nport: 18080\n")
            path = f.name
        try:
            r = self.run_cli("--to-json", path)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(json.loads(r.stdout), {"model": "q2_0", "port": 18080})
        finally:
            os.unlink(path)

    def test_error_exit_code(self):
        with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False, encoding="utf-8") as f:
            f.write("x: 'oops\n")
            path = f.name
        try:
            r = self.run_cli("--to-json", path)
            self.assertEqual(r.returncode, 1)
            self.assertIn("line 1", r.stderr)
        finally:
            os.unlink(path)

    def test_usage(self):
        self.assertEqual(self.run_cli().returncode, 2)


class RepoConfigsTests(unittest.TestCase):
    def test_all_repo_configs_parse(self):
        yamls = sorted((ROOT / "config").glob("*.yaml"))
        self.assertTrue(yamls, "no config/*.yaml found")
        for path in yamls:
            with self.subTest(path=path.name):
                got = yamlite.load(path)
                self.assertIsInstance(got, dict)
                self.assertTrue(got)

    def test_launch_config_shape(self):
        got = yamlite.load(ROOT / "config" / "qwen4-35b-a3b-gsq-rco-iq3_s-256k-rdna2.yaml")
        self.assertEqual(got["port"], 18080)
        self.assertIsInstance(got["port"], int)
        self.assertIs(got["noTui"], True)
        self.assertEqual(got["env"]["STRATA_ENGINE_BACKEND"], "hip-rdna2")
        self.assertEqual(got["env"]["STRATA_RDNA2_PERF"], "0")       # the string, not 0
        self.assertEqual(got["images"]["args"][3], "0.25")           # the string, not the float 0.25
        self.assertIsInstance(got["images"]["args"][3], str)
        self.assertEqual(got["images"]["sd_cpp"], "2988060")         # the string, not the int
        self.assertEqual(got["gpu"], "AMD Radeon RX 6950 XT")
        self.assertEqual(got["mtp"], "on")                           # not a boolean


if __name__ == "__main__":
    unittest.main(verbosity=2)