import json
import os
import random
import re
import sys
import tempfile
import unittest
from unittest import mock

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
sys.path.insert(0, os.path.join(ROOT, "engine", "tools"))
import miniyaml  # noqa: E402
import validator  # noqa: E402

try:
    import yaml
except ImportError:  # the differential tests skip themselves
    yaml = None

TAIL = "; keep it to simple 'key: value' lines"


def nest(n):
    """n nested mappings, one key per line, ending in a scalar."""
    lines = [("  " * i) + f"k{i}:" for i in range(n - 1)]
    return "\n".join(lines + [("  " * (n - 1)) + "k: 1"]) + "\n"


class Supported(unittest.TestCase):
    def test_scalars(self):
        doc = ("s: bare words\nq1: \"two words\"\nq2: 'it''s'\ni: 42\nneg: -7\npos: +3\nf: 4.0\nnf: -0.25\nlead: .5\n"
               "t: true\nF: False\nn1: null\nn2: ~\nn3: NULL\nempty:\n")
        self.assertEqual(miniyaml.loads(doc), {
            "s": "bare words", "q1": "two words", "q2": "it's", "i": 42, "neg": -7, "pos": 3, "f": 4.0, "nf": -0.25,
            "lead": 0.5, "t": True, "F": False, "n1": None, "n2": None, "n3": None, "empty": None})

    def test_case_insensitive_true_false_null(self):
        self.assertEqual(miniyaml.loads("a: TRUE\nb: fAlSe\nc: Null\n"), {"a": True, "b": False, "c": None})

    def test_yes_no_on_off_stay_strings(self):
        got = miniyaml.loads("a: yes\nb: No\nc: ON\nd: off\ne: y\nf: n\ng: Y\n")
        self.assertEqual(got, {"a": "yes", "b": "No", "c": "ON", "d": "off", "e": "y", "f": "n", "g": "Y"})

    def test_quoted_look_alikes_stay_strings(self):
        got = miniyaml.loads('a: "true"\nb: "null"\nc: "42"\nd: "4.0"\ne: "~"\nf: ""\n')
        self.assertEqual(got, {"a": "true", "b": "null", "c": "42", "d": "4.0", "e": "~", "f": ""})

    def test_leading_zero_numbers_stay_strings(self):
        # a zip code or a phone number must never turn into an int (PyYAML would read 0123 as octal)
        self.assertEqual(miniyaml.loads("zip: 02134\nz: 0123\nzero: 0\n"), {"zip": "02134", "z": "0123", "zero": 0})

    def test_double_quote_escapes(self):
        got = miniyaml.loads(r'a: "line\nbreak\ttab \"q\" \\ \u00e9 \x41 \/"' + "\n")
        self.assertEqual(got["a"], 'line\nbreak\ttab "q" \\ \u00e9 A /')

    def test_comments(self):
        doc = "# top\na: 1 # trailing\nb: \"x # not a comment\"\nc: 'y # nor this'\nd: http://example.com/p#frag\n  # indented comment\n# end\n"
        self.assertEqual(miniyaml.loads(doc), {"a": 1, "b": "x # not a comment", "c": "y # nor this", "d": "http://example.com/p#frag"})

    def test_nested_mappings_any_consistent_indent(self):
        self.assertEqual(miniyaml.loads("a:\n    b:\n        c: 1\n    d: 2\ne:\n  f: 3\n"),
                         {"a": {"b": {"c": 1}, "d": 2}, "e": {"f": 3}})

    def test_block_lists(self):
        self.assertEqual(miniyaml.loads("a:\n  - 1\n  - two\n  - \"3\"\n  - ~\n  -\nb: x\n"), {"a": [1, "two", "3", None, None], "b": "x"})

    def test_list_at_the_same_indent_as_its_key(self):
        self.assertEqual(miniyaml.loads("a:\n- 1\n- 2\nb: 3\n"), {"a": [1, 2], "b": 3})

    def test_inline_lists(self):
        got = miniyaml.loads("a: [1, two, \"three, 3\", 'four']\nb: []\nc: [ x ,y ]\nd: [a, b,]\ne: [true, null, 2.5]\n")
        self.assertEqual(got, {"a": [1, "two", "three, 3", "four"], "b": [], "c": ["x", "y"], "d": ["a", "b"], "e": [True, None, 2.5]})

    def test_top_level_list_and_empty_documents(self):
        self.assertEqual(miniyaml.loads("- a\n- b\n"), ["a", "b"])
        self.assertIsNone(miniyaml.loads(""))
        self.assertIsNone(miniyaml.loads("# only a comment\n\n   \n"))

    def test_quoted_keys_and_dotted_keys(self):
        self.assertEqual(miniyaml.loads("\"key with space\": 1\n'other': 2\na.b: 3\n"), {"key with space": 1, "other": 2, "a.b": 3})

    def test_unicode(self):
        self.assertEqual(miniyaml.loads("name: \"Zo\u00eb M\u00fcller\"\ncity: Z\u00fcrich\n\u540d: \u5024\n"),
                         {"name": "Zo\u00eb M\u00fcller", "city": "Z\u00fcrich", "\u540d": "\u5024"})

    def test_crlf_and_lone_cr(self):
        want = {"a": 1, "b": {"c": [1, 2]}, "d": "x"}
        self.assertEqual(miniyaml.loads("a: 1\r\nb:\r\n  c: [1, 2]\r\nd: x\r\n"), want)
        self.assertEqual(miniyaml.loads("a: 1\rb:\r  c: [1, 2]\rd: x\r"), want)

    def test_bom(self):
        self.assertEqual(miniyaml.loads("\ufeffa: 1\n"), {"a": 1})
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "a.yaml")
            with open(p, "wb") as fh:
                fh.write(b"\xef\xbb\xbfa: 1\r\nb: 2\r\n")
            self.assertEqual(miniyaml.load(p), {"a": 1, "b": 2})

    def test_depth_cap_allows_twelve(self):
        self.assertIsInstance(miniyaml.loads(nest(12)), dict)

    def test_size_cap_allows_the_limit(self):
        self.assertEqual(len(miniyaml.loads("a: " + "x" * (miniyaml.MAX_BYTES - 4) + "\n")["a"]), miniyaml.MAX_BYTES - 4)


class Refused(unittest.TestCase):
    CASES = [
        ("anchor", "a: &x 1\n", 1, "anchors"),
        ("alias", "a: 1\nb: *x\n", 2, "aliases"),
        ("tag", "a: !!str 1\n", 1, "tags"),
        ("multi-document", "a: 1\n---\nb: 2\n", 2, "multiple documents"),
        ("document end", "a: 1\n...\n", 2, "multiple documents"),
        ("flow mapping", "a: 1\nb: {c: 1}\n", 2, "flow mappings"),
        ("flow mapping as a list item", "a:\n  - {c: 1}\n", 2, "flow mappings"),
        ("tab indent", "a:\n\tb: 1\n", 2, "tabs"),
        ("tab after the colon", "a:\tb\n", 1, "tab"),
        ("duplicate key", "a: 1\nb: 2\na: 3\n", 3, "duplicate key"),
        ("complex key", "? a\n: b\n", 1, "complex keys"),
        ("unterminated double quote", "a: 1\nb: \"open\n", 2, "unterminated"),
        ("unterminated single quote", "a: 'open\n", 1, "unterminated"),
        ("text after a quote", "a: \"x\" y\n", 1, "after the closing"),
        ("bad escape", 'a: "\\q"\n', 1, "escape"),
        ("indent deeper than its key", "a:\n  b: 1\n    c: 2\n", 3, "indentation"),
        ("dedent to nowhere", "a:\n    b: 1\n  c: 2\n", 3, "indentation"),
        ("continuation line", "a: 1\n  b: 2\n", 2, "indentation"),
        ("list and keys mixed", "- a\nb: 1\n", 2, "indentation"),
        ("block scalar |", "a: |\n  text\n", 1, "block scalars"),
        ("block scalar >", "a: >\n  text\n", 1, "block scalars"),
        ("list of mappings", "a:\n  - b: 1\n", 2, "not allowed here"),
        ("nested block under a bare dash", "a:\n  -\n    b: 1\n", 3, "bare '-'"),
        ("nested dash", "a:\n  - - b\n", 2, "nested"),
        ("nested inline list", "a: [[1], 2]\n", 1, "nested inline"),
        ("unclosed inline list", "a: [1, 2\n", 1, "close"),
        ("empty inline item", "a: [1,,2]\n", 1, "empty item"),
        ("flow pair in a list", "a: [b: 1]\n", 1, "not allowed here"),
        ("colon space in a bare value", "a: b: c\n", 1, "not allowed here"),
        ("not key value", "a: 1\njust some text\n", 2, "key: value"),
        ("empty key", ": 1\n", 1, "empty key"),
        ("reserved character", "a: @x\n", 1, "cannot start"),
        ("key is a flow list", "[a]: 1\n", 1, "flow"),
        ("control character", "a: 1\nb: \x01\n", 2, "control character"),
        ("deeper than 12", nest(13), 13, "deeper than 12"),
    ]

    def test_each_refusal_names_its_line_and_the_fix(self):
        for name, doc, line, frag in self.CASES:
            with self.subTest(name):
                with self.assertRaises(ValueError) as cm:
                    miniyaml.loads(doc)
                msg = str(cm.exception)
                self.assertTrue(msg.startswith(f"answers.yaml line {line}: "), msg)
                self.assertTrue(msg.endswith(TAIL), msg)
                self.assertIn(frag, msg)

    def test_too_large(self):
        with self.assertRaises(ValueError) as cm:
            miniyaml.loads("a: " + "x" * miniyaml.MAX_BYTES + "\n")
        self.assertTrue(str(cm.exception).startswith("answers.yaml line 1: "))
        self.assertIn("200 KB", str(cm.exception))

    def test_invalid_utf8_file(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "a.yaml")
            with open(p, "wb") as fh:
                fh.write(b"a: \xff\xfe\n")
            with self.assertRaisesRegex(ValueError, r"^answers\.yaml line 1: .*UTF-8"):
                miniyaml.load(p)

    def test_an_error_never_quotes_the_file(self):
        # the answers hold personal data: a parse error must say where and what, never the text
        for doc in ('secret: "hunter2 &oops\n', "pw: hunter2: x\n", "a: 1\na: hunter2\n", "x: [hunter2,,]\n", "hunter2\n"):
            with self.subTest(doc=doc):
                with self.assertRaises(ValueError) as cm:
                    miniyaml.loads(doc)
                self.assertNotIn("hunter2", str(cm.exception))

    def test_random_garbage_only_ever_raises_the_documented_error(self):
        rnd = random.Random(1234)
        bits = ["a", "b", ": ", ":", "- ", "-", "\n", "  ", "    ", '"', "'", "[", "]", "{", "}", "#", " #", "&", "*", "!", "|", ">",
                "?", "---", "\t", "1", "1.5", "true", "null", "~", "\u00e9", ",", "\\", "\r", "\x00", "%", "@", "`"]
        for _ in range(1500):
            doc = "".join(rnd.choice(bits) for _ in range(rnd.randint(1, 40)))
            try:
                miniyaml.loads(doc)
            except ValueError as e:
                self.assertRegex(str(e), r"^answers\.yaml line \d+: .+; keep it to simple 'key: value' lines$", repr(doc))


# ---- a random-structure round trip: emit the subset from known data, parse it back (no PyYAML needed) ----
SAFE_WORDS = ["alpha", "beta gamma", "x-y", "Zo\u00eb", "http://example.com/p", "a.b"]
AWKWARD = ["yes", "No", "on", "123", "0123", "4.5", "true", "null", "~", "a: b", "# x", "", " lead", "trail ", "it's", 'say "hi"',
           "tab\there", "line\nbreak", "- dash", "[x]", "{y}", "&z", "*w", "!t", "|p", ">q", "@r", "%s", "caf\u00e9, ol\u00e9"]


def gen_scalar(r):
    k = r.random()
    if k < 0.2:
        return r.randint(-50, 5000)
    if k < 0.3:
        return r.choice([0.5, -2.25, 4.0, 1.75])
    if k < 0.4:
        return r.choice([True, False, None])
    return r.choice(SAFE_WORDS if k < 0.65 else AWKWARD)


def gen_node(r, depth):
    k = r.random()
    if depth >= 4 or k < 0.35:
        return gen_scalar(r)
    if k < 0.65:
        return [gen_scalar(r) for _ in range(r.randint(1, 4))]
    return {f"k{i}_{r.choice(['a', 'b', 'c'])}": gen_node(r, depth + 1) for i in range(r.randint(1, 4))}


def emit_scalar(v, r):
    if v is None:
        return r.choice(["null", "~", "Null"])
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return repr(v)
    if v in SAFE_WORDS and r.random() < 0.5:
        return v
    return json.dumps(v, ensure_ascii=r.random() < 0.5)  # JSON strings are valid double-quoted YAML


def emit(node, r, ind, step, out):
    pad = " " * ind
    if isinstance(node, dict):
        for k, v in node.items():
            key = k if r.random() < 0.7 else json.dumps(k)
            if isinstance(v, dict):
                out.append(f"{pad}{key}:")
                emit(v, r, ind + step, step, out)
            elif isinstance(v, list):
                if r.random() < 0.5:
                    out.append(f"{pad}{key}: [" + ", ".join(emit_scalar(x, r) for x in v) + "]")
                else:
                    out.append(f"{pad}{key}:")
                    emit(v, r, ind + (step if r.random() < 0.7 else 0), step, out)
            else:
                out.append(f"{pad}{key}: {emit_scalar(v, r)}" + (r.choice(["", "  # note"])))
    else:
        for x in node:
            out.append(f"{pad}- {emit_scalar(x, r)}")


class RoundTrip(unittest.TestCase):
    def test_random_structures_round_trip(self):
        r = random.Random(20261204)
        for n in range(300):
            data = {f"top{i}": gen_node(r, 1) for i in range(r.randint(1, 4))}
            out = []
            emit(data, r, 0, r.choice([1, 2, 4]), out)
            text = ("\r\n" if r.random() < 0.2 else "\n").join(out) + "\n"
            with self.subTest(n=n):
                self.assertEqual(miniyaml.loads(text), data, text)


# ---- differential tests against PyYAML (skipped when it is not installed) ----
DOCS = [
    "a: 1\n", "a: -3\nb: +4\n", "a: 1.5\nb: -0.25\nc: .5\n", "a: true\nb: False\nc: NULL\nd: ~\ne: null\n",
    "a: \"x y\"\nb: 'it''s'\nc: \"tab\\there\"\n", "a:\n  b:\n    c: 1\n  d: 2\ne: 3\n", "a:\n  - 1\n  - two\n  - \"3\"\n",
    "a:\n- 1\n- 2\nb: 3\n", "a: [1, two, \"three, 3\", 'four']\n", "a: []\n", "# top\na: 1 # trail\nb: \"x # not a comment\"\n# end\n",
    "a: http://example.com/x#frag\n", "a: x:y\n", "name: \"Zo\u00eb M\u00fcller\"\ncity: Z\u00fcrich\n",
    "a:\nb:\n  c:\n", "\"key with space\": 1\n'other': 2\n", "a:\n    b: 1\nc:\n  d: 2\n", "a: 3.11\nb: \"3.11\"\n", "a: -x\n",
    "a: a-b-c\nb: x_y\n", "- a\n- b\n", "a: 1\n\n\nb: 2\n","a: \"l\\nb \\u00e9 \\x41\"\n", "a: hello world # comment\n",
    "a: [ 1 , 2 ,3 ]\nb: [a, b,]\n", "a:\n b:\n  c:\n   d:\n    e: 5\n", "a.b: 1\nwork_authorization.us: null\n",
    "a: \"true\"\nb: \"null\"\nc: \"1\"\n", "a:\n  x: [1, 2]\n  y:\n    - p\n    - q\nz: end\n", "a: 'single # hash'\nb: \"dq: colon\"\n",
]


@unittest.skipIf(yaml is None, "PyYAML is not installed")
class Differential(unittest.TestCase):
    def test_table_of_documents_agrees_with_pyyaml(self):
        self.assertEqual(len(DOCS), 30)
        for i, doc in enumerate(DOCS):
            with self.subTest(i=i, doc=doc):
                self.assertEqual(miniyaml.loads(doc), yaml.safe_load(doc))

    def test_every_shipped_template_agrees_with_pyyaml(self):
        files = [os.path.join(dp, f) for dp, _, fs in os.walk(os.path.join(ROOT, "templates")) for f in fs if f.endswith((".yaml", ".yml"))]
        self.assertGreaterEqual(len(files), 2)
        for p in files:
            with self.subTest(p=os.path.relpath(p, ROOT)):
                with open(p, encoding="utf-8") as fh:
                    text = fh.read()
                self.assertEqual(miniyaml.loads(text), yaml.safe_load(text))

    def test_random_structures_agree_with_pyyaml(self):
        r = random.Random(77)
        for n in range(150):
            data = {f"top{i}": gen_node(r, 1) for i in range(r.randint(1, 3))}
            out = []
            emit(data, r, 0, r.choice([2, 4]), out)
            text = "\n".join(out) + "\n"
            with self.subTest(n=n):
                self.assertEqual(miniyaml.loads(text), yaml.safe_load(text), text)


class Templates(unittest.TestCase):
    def test_every_shipped_yaml_template_parses_with_miniyaml(self):
        files = [os.path.join(dp, f) for dp, _, fs in os.walk(os.path.join(ROOT, "templates")) for f in fs if f.endswith((".yaml", ".yml"))]
        self.assertGreaterEqual(len(files), 2, "templates/profile should hold answers and preferences")
        for p in files:
            with self.subTest(p=os.path.relpath(p, ROOT)):
                self.assertIsInstance(miniyaml.load(p), dict)

    def test_answers_template_covers_every_gated_namespace_as_null(self):
        a = miniyaml.load(os.path.join(ROOT, "templates", "profile", "answers.example.yaml"))
        for ns in validator.ANSWER_NAMESPACE.values():
            with self.subTest(ns=ns):
                self.assertIn(ns, a)
                self.assertIsInstance(a[ns], dict)
                self.assertTrue(any(v is None for v in a[ns].values()), f"{ns} needs at least one null answer")
                self.assertEqual({k for k, v in a[ns].items() if v is not None}, set(), f"{ns} must not carry a value that could be submitted")
        self.assertEqual(a["contact"]["email"], "ann@example.com")

    def test_template_gated_answers_are_never_explicit(self):
        a = miniyaml.load(os.path.join(ROOT, "templates", "profile", "answers.example.yaml"))
        gated = set(validator.ANSWER_NAMESPACE.values())
        leaves = [p for p, _ in validator._leaves(a)]
        self.assertEqual([p for p in leaves if p.split(".")[0] in gated], [])


class LoadAnswers(unittest.TestCase):
    def _write(self, d, text):
        p = os.path.join(d, "answers.yaml")
        with open(p, "w", encoding="utf-8", newline="") as fh:
            fh.write(text)
        return p

    def test_without_pyyaml_the_fallback_reads_the_file(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(sys.modules, {"yaml": None}):
            p = self._write(d, "contact:\r\n  first: Ann\r\nsalary:\r\n  expected_min: null\r\n")
            self.assertEqual(validator.load_answers(p), {"contact": {"first": "Ann"}, "salary": {"expected_min": None}})
            self.assertEqual(validator.load_answers(self._write(d, "# nothing\n")), {})

    def test_without_pyyaml_an_unsupported_file_says_which_line(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(sys.modules, {"yaml": None}):
            with self.assertRaisesRegex(ValueError, r"^answers\.yaml line 2: .*key: value"):
                validator.load_answers(self._write(d, "a: 1\nb: {c: 1}\n"))

    def test_without_pyyaml_the_cli_reports_a_parse_error_as_exit_2(self):
        import contextlib
        import io
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(sys.modules, {"yaml": None}):
            ans =self._write(d, "a: &x 1\n")
            snap = os.path.join(d, "s.json")
            with open(snap, "w", encoding="utf-8") as fh:
                fh.write('{"fields": []}')
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = validator.main(["--snapshot", snap, "--answers", ans, "--gates", os.path.join(ROOT, "queue", "gates.json")])
            self.assertEqual(code, 2)
            self.assertIn("answers.yaml line 1", json.loads(out.getvalue())["error"])

    def test_with_pyyaml_the_behaviour_is_unchanged(self):
        if yaml is None:
            self.skipTest("PyYAML is not installed")
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(validator.load_answers(self._write(d, "contact: {first: Jane}\n")), {"contact": {"first": "Jane"}})

    def test_json_answers_still_load(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "answers.json")
            with open(p, "w", encoding="utf-8") as fh:
                fh.write('{"contact": {"first": "Jane"}}')
            self.assertEqual(validator.load_answers(p), {"contact": {"first": "Jane"}})

    def test_the_fallback_import_survives_an_isolated_interpreter(self):
        # python -I does not put the script folder on sys.path, which is how the engine starts its tools
        import subprocess
        code = ("import sys; sys.modules['yaml'] = None; sys.path.insert(0, sys.argv[1]); import validator, os, tempfile; "
                "sys.path.remove(sys.argv[1]); d = tempfile.mkdtemp(); p = os.path.join(d, 'a.yaml'); open(p, 'w').write('a: 1\\n'); "
                "print(validator.load_answers(p))")
        r = subprocess.run([sys.executable, "-I", "-c", code, os.path.join(ROOT, "engine", "tools")], capture_output=True, text=True)
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "{'a': 1}"), r.stderr)


if __name__ == "__main__":
    unittest.main()
