"""One rule set for queue/gates.json: the Python loader judges the shared table (tests/py/gates_verdict.py) as the table says.
The PowerShell loader is held to the same table, and to this loader's verdicts, by tests/gates-parity.test.ps1.
Run: python -I -m unittest discover -s tests/py -p "test_gates_parity.py"
"""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import gates_verdict  # noqa: E402


class GatesParityTest(unittest.TestCase):
    def test_the_table_is_big_and_covers_both_verdicts(self):
        rows = gates_verdict.table()
        self.assertGreaterEqual(len(rows), 30)
        self.assertEqual(len({n for n, _, _ in rows}), len(rows), "document names must be unique")
        self.assertTrue({"ok", "bad"} <= {w for _, _, w in rows})
        self.assertTrue(any(d.startswith(gates_verdict.BOM) for _, d, _ in rows))
        self.assertTrue(any(b"\r\n" in d for _, d, _ in rows))

    def test_every_document_gets_its_expected_verdict(self):
        with tempfile.TemporaryDirectory() as d:
            for name, data, want in gates_verdict.table():
                p = Path(d) / name
                p.write_bytes(data)
                with self.subTest(name):
                    self.assertEqual(gates_verdict.verdict(p), want)

    def test_the_helper_script_prints_one_verdict_per_file_and_agrees_with_expected_txt(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(gates_verdict.main(["x", "--write", d]), 0)
            out = subprocess.run([sys.executable, "-I", str(HERE / "gates_verdict.py"), d], capture_output=True, text=True, timeout=120)
            self.assertEqual(out.returncode, 0, out.stderr)
            expected = (Path(d) / "expected.txt").read_text(encoding="utf-8").splitlines()
            self.assertEqual(sorted(out.stdout.splitlines()), sorted(expected))
            self.assertEqual(len(expected), len(gates_verdict.table()))

    def test_a_bom_is_accepted(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "g.json"
            p.write_bytes(gates_verdict.build(bom=True))
            import validator
            self.assertEqual(validator.load_gates(p)["version"], 1)


if __name__ == "__main__":
    unittest.main()
