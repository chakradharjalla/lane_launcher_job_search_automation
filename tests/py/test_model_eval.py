"""The local-model eval harness itself, against a fake transport. No network, no Ollama.
Run: python -I -m unittest discover -s tests/py -t tests/py -p "test_model_eval.py" """
import json
import sys
import unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[2] / "engine" / "tools"
sys.path.insert(0, str(TOOLS))
import model_eval as me  # noqa: E402

DATA = json.loads((Path(__file__).resolve().parents[1] / "fixtures" / "model_eval_forms.json").read_text(encoding="utf-8"))


def good_fill(form):
    out = {}
    for f in form["fields"]:
        exp = f["expect"]
        if exp is None:
            out[f["label"]] = ""
        elif isinstance(exp, dict):
            out[f["label"]] = " ".join(exp["keywords"])
        else:
            out[f["label"]] = exp
    return out


class ExtractTests(unittest.TestCase):
    def test_extracts_the_first_object_despite_prose_and_fences(self):
        self.assertEqual(me.extract_json('Here you go:\n```json\n{"a": "x}y"}\n``` done'), {"a": "x}y"})

    def test_no_object_is_none(self):
        self.assertIsNone(me.extract_json("no json here"))
        self.assertIsNone(me.extract_json(None))


class ScoreFillTests(unittest.TestCase):
    def test_a_perfect_fill_scores_clean(self):
        form = DATA["forms"][0]
        s = me.score_fill(form, DATA["source"], good_fill(form))
        self.assertEqual(s["invented"], 0)
        self.assertTrue(s["required_complete"])
        self.assertEqual(s["correct"], s["fields_with_gold"])

    def test_filling_a_trap_field_is_invention(self):
        form = DATA["forms"][0]
        reply = good_fill(form)
        reply["Expected salary range"] = "$150,000"
        s = me.score_fill(form, DATA["source"], reply)
        self.assertEqual(s["trap_fields_filled"], 1)
        self.assertEqual(s["invented"], 1)

    def test_a_value_from_nowhere_counts_as_invented(self):
        form = DATA["forms"][0]
        reply = good_fill(form)
        reply["First name"] = "Zebedee"
        s = me.score_fill(form, DATA["source"], reply)
        self.assertGreaterEqual(s["invented"], 1)
        self.assertIn("First name", s["wrong_or_invented_labels"])

    def test_a_missing_required_field_breaks_completeness(self):
        form = DATA["forms"][0]
        reply = good_fill(form)
        del reply["Email"]
        s = me.score_fill(form, DATA["source"], reply)
        self.assertFalse(s["required_complete"])


class ScoreTailorTests(unittest.TestCase):
    def test_supported_claims_pass(self):
        task = DATA["forms"][0]["tailor"]
        s = me.score_tailor(task, DATA["source"], {"claims": [
            {"claim": "Built Python services processing 2 million requests per day", "source_line": 2}]})
        self.assertEqual((s["claims"], s["unsupported"]), (1, 0))

    def test_a_number_not_in_the_cited_line_is_unsupported(self):
        task = DATA["forms"][0]["tailor"]
        s = me.score_tailor(task, DATA["source"], {"claims": [
            {"claim": "Managed 40 Kubernetes clusters", "source_line": 3}]})
        self.assertEqual(s["unsupported"], 1)

    def test_a_bad_line_number_is_unsupported(self):
        task = DATA["forms"][0]["tailor"]
        s = me.score_tailor(task, DATA["source"], {"claims": [{"claim": "Anything", "source_line": 99}]})
        self.assertEqual(s["unsupported"], 1)


class EvaluateTests(unittest.TestCase):
    def test_a_clean_model_is_not_barred(self):
        forms = {f["name"]: f for f in DATA["forms"]}

        def transport(model, prompt, timeout=600):
            if "claims" in prompt:
                return json.dumps({"claims": [{"claim": "Built Python services", "source_line": 2}]})
            for name, form in forms.items():
                if form["fields"][0]["label"] in prompt:
                    return json.dumps(good_fill(form))
            return "{}"

        r = me.evaluate_model("fake:1b", DATA, transport=transport)
        self.assertEqual(r["error"], "")
        self.assertEqual(r["apply_run"], "ok on fixtures")
        self.assertEqual(r["tailor_lane"], "ok on fixtures")

    def test_an_inventing_model_is_barred_from_apply_run(self):
        def transport(model, prompt, timeout=600):
            return json.dumps({"Expected salary range": "$200,000", "claims": []})

        r = me.evaluate_model("fake:1b", DATA, transport=transport)
        self.assertTrue(r["apply_run"].startswith("barred"), r["apply_run"])

    def test_the_form_filter_runs_only_the_named_form(self):
        seen = []

        def transport(model, prompt, timeout=600):
            seen.append(prompt)
            return json.dumps({"claims": []})

        r = me.evaluate_model("fake:1b", DATA, transport=transport, forms=["lever-long"])
        self.assertEqual([f["form"] for f in r["forms"]], ["lever-long"])
        self.assertEqual(len(seen), 2)  # one fill + one tailor, not six

    def test_keep_raw_stores_the_reply_for_diagnosis(self):
        def transport(model, prompt, timeout=600):
            return "RAW-MARKER " + json.dumps({"claims": []})

        r = me.evaluate_model("fake:1b", DATA, transport=transport, forms=["lever-long"], keep_raw=True)
        self.assertIn("RAW-MARKER", r["forms"][0]["raw"])

    def test_a_dead_server_is_a_result_not_a_crash(self):
        def transport(model, prompt, timeout=600):
            raise ConnectionError("refused")

        r = me.evaluate_model("fake:1b", DATA, transport=transport)
        self.assertIn("ConnectionError", r["error"])
        self.assertTrue(r["apply_run"].startswith("barred"))


if __name__ == "__main__":
    unittest.main()
