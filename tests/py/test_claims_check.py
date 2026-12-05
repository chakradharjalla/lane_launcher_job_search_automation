"""claims_check: the deterministic truthfulness gate. Run: python -I -m unittest discover -s tests/py -p "test_claims_check.py" """
import contextlib
import io
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools"))
import claims_check  # noqa: E402

RESUME = """# Ann Example
ann@example.com

## Experience
Senior Engineer, ExampleCo, 2019 - 2022
- Led a team of 4 engineers building a payments API on AWS.
- Cut batch runtime by 35% and reduced costs by $120K per year.

Engineer, Initech Labs, 2016 - 2019
- Built internal tools in Python and PostgreSQL for 3 years.

## Education
B.S. Computer Science, State University, 2016

## Certifications
- AWS Certified Developer
"""
LED = "Led a team of 4 engineers building a payments API on AWS."
BUILT = "Built internal tools in Python and PostgreSQL for 3 years."


def run(claims, outputs=None, posting="", answers="", resume=RESUME):
    return claims_check.check(resume, claims, outputs or {"cover.md": "Dear Hiring Manager,"}, posting, answers)


def one(claim, source):
    return run([{"claim": claim, "source": source}])["claims"][0]


class ClaimTests(unittest.TestCase):
    def test_exact_line_passes(self):
        r = run([{"claim": LED, "source": LED}])
        self.assertEqual(r["overall"], "PASS")
        self.assertEqual(r["claims"][0]["result"], "PASS")

    def test_legitimate_reorder_with_identical_facts_passes(self):
        c = one("Using PostgreSQL and Python, built internal tools at Initech Labs for 3 years", BUILT)
        self.assertEqual(c["result"], "PASS", c)

    def test_source_with_bullet_marker_or_without_both_match(self):
        self.assertEqual(one("Led 4 engineers", "- " + LED)["result"], "PASS")
        self.assertEqual(one("Led 4 engineers", LED)["result"], "PASS")

    def test_source_not_in_resume(self):
        c = one("Led a team of 4 engineers", "Led a team of 4 engineers at ExampleCo")
        self.assertEqual(c["result"], "FAIL")
        self.assertIn("source-not-in-resume", c["reasons"])

    def test_empty_or_missing_source_is_never_a_match(self):
        for src in ("", "   ", "\n"):
            self.assertIn("source-not-in-resume", one("Built tools", src)["reasons"])
        r = run([{"claim": "x"}, "not a dict", {"claim": 5, "source": "y"}])
        self.assertTrue(all(c["result"] == "FAIL" and "malformed-claim" in c["reasons"] for c in r["claims"]))

    def test_invented_employer(self):
        c = one("Senior Engineer at Globex Corporation, 2019 - 2022", "Senior Engineer, ExampleCo, 2019 - 2022")
        self.assertEqual(c["result"], "FAIL")
        self.assertIn("unsupported-name:Globex", c["reasons"])
        self.assertIn("unsupported-name:Corporation", c["reasons"])

    def test_inflated_number(self):
        c = one("Built internal tools in Python and PostgreSQL for 5 years", BUILT)
        self.assertEqual(c["result"], "FAIL")
        self.assertEqual(c["reasons"], ["unsupported-number:5"])
        self.assertEqual(c["reason"], "unsupported-number:5")

    def test_inflated_percent_and_money(self):
        self.assertEqual(one("Cut batch runtime by 53%", "Cut batch runtime by 35% and reduced costs by $120K per year.")["reasons"],
                         ["unsupported-number:53%"])
        self.assertEqual(one("Cut costs by $150K per year", "Cut batch runtime by 35% and reduced costs by $120K per year.")["reasons"],
                         ["unsupported-number:150k"])
        # the same value written another way is the same fact
        self.assertEqual(one("Cut batch runtime by 35 percent", "Cut batch runtime by 35% and reduced costs by $120K per year.")["result"], "PASS")

    def test_spelled_out_number_is_checked_too(self):
        self.assertEqual(one("Built internal tools for ten years", BUILT)["reasons"], ["unsupported-number:10"])
        self.assertEqual(one("Built internal tools for three years", BUILT)["result"], "PASS")

    def test_invented_certification_and_tool(self):
        c = one("Certified Kubernetes Administrator and AWS Certified Developer", "AWS Certified Developer")
        self.assertEqual(c["result"], "FAIL")
        self.assertIn("unsupported-name:Kubernetes", c["reasons"])
        self.assertIn("unsupported-name:Administrator", c["reasons"])
        self.assertNotIn("unsupported-name:AWS", c["reasons"])

    def test_invented_year(self):
        self.assertEqual(one("Senior Engineer, ExampleCo, 2017 - 2022", "Senior Engineer, ExampleCo, 2019 - 2022")["reasons"],
                         ["unsupported-number:2017"])

    def test_unicode_and_whitespace_variations_in_the_source(self):
        variants = [
            "LED   A TEAM OF 4   ENGINEERS building a payments api on aws.",                 # case + runs of spaces
            "Led a team of 4 engineers\nbuilding a payments API on AWS.",          # no-break space, newline
            "Ｌｅｄ a team of 4 engineers building a payments API on AWS.",     # full-width letters (NFKC)
            "Led a team of 4 engineers​ building a payments API on AWS.",               # zero-width space
            "  \tLed a team of 4 engineers building a payments API on AWS.  ",
        ]
        for v in variants:
            self.assertEqual(one("Led 4 engineers", v)["result"], "PASS", repr(v))

    def test_dash_and_quote_variants(self):
        self.assertEqual(one("Senior Engineer at ExampleCo", "Senior Engineer, ExampleCo, 2019 – 2022")["result"], "PASS")
        resume = RESUME + "- Ann's team shipped it.\n"
        r = run([{"claim": "Ann’s team shipped it", "source": "Ann’s team shipped it."}], resume=resume)
        self.assertEqual(r["overall"], "PASS")

    def test_capitalised_word_at_sentence_start_is_not_a_name(self):
        for claim in ("Delivered a payments API on AWS with 4 engineers", "Managed costs. Reduced them by 35%."):
            self.assertEqual(one(claim, LED if "payments" in claim else "Cut batch runtime by 35% and reduced costs by $120K per year.")["result"],
                             "PASS", claim)

    def test_months_days_and_common_acronyms_are_not_names(self):
        c = one("Available Monday to Friday from March, reporting to the CEO and HR in the US", LED)
        self.assertEqual(c["result"], "PASS", c)

    def test_names_are_matched_case_insensitively_and_possessives(self):
        self.assertEqual(one("Built tools in postgresql and PYTHON at Initech's Labs", BUILT)["result"], "PASS")

    def test_dotted_and_symbol_names(self):
        resume = RESUME + "- Wrote services in Node.js and C++ with C#.\n"
        src = "Wrote services in Node.js and C++ with C#."
        self.assertEqual(run([{"claim": "Node.js and C++ services", "source": src}], resume=resume)["overall"], "PASS")
        self.assertIn("unsupported-name:Rust", run([{"claim": "Wrote services in Rust", "source": src}], resume=resume)["claims"][0]["reasons"])

    def test_overall_fails_if_any_claim_fails(self):
        r = run([{"claim": LED, "source": LED}, {"claim": "Led 40 engineers", "source": LED}])
        self.assertEqual([c["result"] for c in r["claims"]], ["PASS", "FAIL"])
        self.assertEqual(r["overall"], "FAIL")

    def test_list_numbering_is_not_a_number(self):
        r = run([{"claim": "1. Built tools in Python", "source": BUILT}])
        self.assertEqual(r["claims"][0]["result"], "PASS")


class OutputTests(unittest.TestCase):
    def out(self, text, **kw):
        r = run([], {"cover.md": text}, **kw)
        return r["outputs"][0], r["overall"]

    def test_text_from_the_master_resume_passes(self):
        o, overall = self.out("Dear Hiring Manager,\n\nI built internal tools in Python for 3 years at Initech Labs.\n\nAnn Example")
        self.assertEqual((o["result"], overall), ("PASS", "PASS"))

    def test_invented_name_or_number_in_an_output_fails(self):
        o, overall = self.out("I led 40 engineers at Globex.")
        self.assertEqual(o["result"], "FAIL")
        self.assertIn("unsupported-number:40", o["reasons"])
        self.assertIn("unsupported-name:Globex", o["reasons"])
        self.assertEqual(overall, "FAIL")

    def test_names_and_numbers_from_the_posting_or_answers_are_allowed(self):
        text = "I am excited by the Staff Engineer role at Hooli, a team of 12, starting 2027, reachable at 555-0100."
        o, _ = self.out(text)
        self.assertEqual(o["result"], "FAIL")
        o, _ = self.out(text, posting="Staff Engineer at Hooli. Team of 12.", answers="phone: 555-0100\nstart_year: 2027\n")
        self.assertEqual(o["result"], "PASS", o)

    def test_each_output_is_reported_by_name(self):
        r = run([], {"a.md": "Fine, in Python.", "b.md": "Worked at Globex."})
        self.assertEqual([(o["file"], o["result"]) for o in r["outputs"]], [("a.md", "PASS"), ("b.md", "FAIL")])

    def test_months_and_headings_do_not_trip_an_output(self):
        o, _ = self.out("## Summary\nStarting in March or June. Skills: Python.\n1. First\n2. Second")
        self.assertEqual(o["result"], "PASS", o)


class CliTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.TemporaryDirectory()
        self.addCleanup(self.d.cleanup)

    def f(self, name, text):
        p = os.path.join(self.d.name, name)
        with open(p, "w", encoding="utf-8") as fh:
            fh.write(text if isinstance(text, str) else json.dumps(text))
        return p

    def cli(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = claims_check.main(list(argv))
        return code, out.getvalue()

    def test_exit_codes(self):
        resume = self.f("resume.md", RESUME)
        good = self.f("good.json", [{"claim": "Led 4 engineers", "source": LED}])
        bad = self.f("bad.json", [{"claim": "Led 40 engineers", "source": LED}])
        cover = self.f("cover.md", "I built internal tools in Python.")
        code, out = self.cli("--resume", resume, "--claims", good, "--output", cover)
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["overall"], "PASS")
        code, out = self.cli("--resume", resume, "--claims", bad, "--output", cover)
        self.assertEqual(code, 1)
        self.assertEqual(json.loads(out)["claims"][0]["reasons"], ["unsupported-number:40"])

    def test_posting_answers_and_two_outputs(self):
        resume = self.f("resume.md", RESUME)
        claims = self.f("claims.json", [])
        a = self.f("a.md", "Python at Hooli")
        b = self.f("b.md", "Python")
        self.assertEqual(self.cli("--resume", resume, "--claims", claims, "--output", a, "--output", b)[0], 1)
        posting = self.f("posting.txt", "Hooli is hiring")
        self.assertEqual(self.cli("--resume", resume, "--claims", claims, "--output", a, "--output", b, "--posting", posting)[0], 0)

    def test_usage_and_file_errors_exit_3(self):
        resume = self.f("resume.md", RESUME)
        cover = self.f("cover.md", "x")
        self.assertEqual(self.cli()[0], 3)
        self.assertEqual(self.cli("--resume", resume, "--claims", os.path.join(self.d.name, "nope.json"), "--output", cover)[0], 3)
        self.assertEqual(self.cli("--resume", resume, "--claims", self.f("c.json", "{not json"), "--output", cover)[0], 3)
        self.assertEqual(self.cli("--resume", resume, "--claims", self.f("d.json", {"claim": "x"}), "--output", cover)[0], 3)

    def test_claim_text_in_the_report_is_truncated(self):
        resume = self.f("resume.md", RESUME)
        claims = self.f("c.json", [{"claim": "Led 4 engineers " + "x" * 500, "source": LED}])
        _, out = self.cli("--resume", resume, "--claims", claims, "--output", self.f("o.md", "x"))
        self.assertLessEqual(len(json.loads(out)["claims"][0]["claim"]), 80)


if __name__ == "__main__":
    unittest.main()
