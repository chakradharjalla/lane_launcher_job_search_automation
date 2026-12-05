import contextlib
import io
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools"))
import validator  # noqa: E402

CATS = ("work-authorization", "sponsorship", "salary", "demographics", "disability",
        "veteran", "criminal-history", "clearance", "legal-attestation")
GATES = {"version": 1, "updated": "2030-01-01", "holdMechanism": {"label": "hold", "source": "t"},
         "autoSubmit": {"enabled": False, "minScore": 75, "sites": ["greenhouse"], "requireVerifierPass": True, "source": "t"},
         "caps": {"perHour": 2, "perDay": 8, "perCompanyPerWeek": 1, "source": "t"},
         "excludedSites": [], "excludedCompanies": [], "frozenItems": [], "sequencing": [],
         "gatedQuestions": [{"category": c, "source": "t"} for c in CATS]}
ANSWERS = {"contact": {"first": "Jane", "email": "jane@example.com", "phone": "555-0100"},
           "work_authorization": {"us": True}, "sponsorship": {"now": False},
           "salary": {"expected_min": None}, "eeo": {"policy": "decline_to_answer"},
           "custom": {"why us": "Because ExampleCo builds useful things."}}


def f(label, value, source="answers", required=True, **kw):
    return {"label": label, "name": label.lower().replace(" ", "_"), "type": "text", "required": required,
            "value": value, "source": source, **kw}


def check(fields, answers=ANSWERS, resume=None):
    return validator.validate(fields, answers, GATES, resume)


class ValidatorTest(unittest.TestCase):
    def reason(self, fields, **kw):
        return check(fields, **kw)["fields"][0]["reason"]

    def test_traced_required_field_passes(self):
        self.assertEqual(check([f("First name", "Jane")])["overall"], "PASS")

    def test_T4_unanswered_required_field_needs_human(self):
        r = check([f("Phone", "")])
        self.assertEqual((r["overall"], r["fields"][0]["reason"], r["needs_human"]), ("FAIL", "missing-required", True))
        self.assertEqual(check([f("Phone", None)])["overall"], "FAIL")

    def test_optional_empty_field_passes(self):
        self.assertEqual(check([f("Middle name", "", required=False)])["overall"], "PASS")

    def test_T5_wrong_injected_value_fails(self):
        self.assertEqual(self.reason([f("Email", "evil@example.com")]), "value-not-in-answers")

    def test_source_not_traceable_fails(self):
        self.assertEqual(self.reason([f("First name", "Jane", source="model")]), "untraceable-source:model")
        self.assertEqual(self.reason([f("First name", "Jane", source=None)]), "untraceable-source:None")

    def test_custom_answer_passes(self):
        self.assertEqual(check([f("Why us", "Because ExampleCo builds useful things.", source="custom")])["overall"], "PASS")

    def test_long_custom_textarea_passes_as_free_text(self):
        # issue #13: a required cover-note textarea is new prose; the claims gate, not tracing, checks it
        long_text = "Dear team, I built data pipelines at ExampleCo for six years and would love to join yours."
        self.assertEqual(self.reason([f("Cover note", long_text, source="custom", type="textarea")]), "ok-custom-free-text")
        # boundary: short textarea text still has to trace, and a long TEXT field is not free text
        self.assertEqual(self.reason([f("Cover note", "hi", source="custom", type="textarea")]), "value-not-in-answers")
        self.assertEqual(self.reason([f("Cover note", long_text, source="custom", type="text")]), "value-not-in-answers")
        # gated textarea still goes through the gated branch, never free text
        self.assertEqual(self.reason([f("Expected salary", long_text, source="custom", type="textarea")], answers={"salary": {"expected_min": None}}), "needs-answer:salary")

    def test_resume_source_checked_against_resume_text(self):
        self.assertEqual(check([f("Last employer", "ExampleCo", source="resume")], resume="Worked at ExampleCo")["overall"], "PASS")
        self.assertEqual(self.reason([f("Last employer", "OtherCo", source="resume")], resume="Worked at ExampleCo"), "value-not-in-resume")

    def test_resume_source_with_an_answer_key_is_decided_by_the_key(self):
        # issue #11 investigation result: this precedence is deliberate (a named key is the more specific
        # claim). Resume-sourced fields must carry NO answer_key; with one, the key decides - see also
        # StrictValuesTest.test_a_resume_value_with_no_resume_text_is_unchecked_and_a_key_still_decides.
        self.assertEqual(self.reason([f("Last employer", "ExampleCo", source="resume", answer_key="contact.nope")], resume="Worked at ExampleCo"), "value-not-in-answers")

    def test_composed_city_state_value_traces(self):
        a = {"contact": {"city": "Springfield", "state": "IL"}}
        self.assertEqual(check([f("Location (city, state)", "Springfield, IL")], answers=a)["overall"], "PASS")
        self.assertEqual(self.reason([f("Location (city, state)", "Springfield, MO")], answers=a), "value-not-in-answers")

    def test_gated_with_explicit_answer_passes(self):
        r = check([f("Are you authorized to work in the US?", "Yes", answer_key="work_authorization.us")])
        self.assertEqual(r["overall"], "PASS")
        r = check([f("Will you require sponsorship?", "No", answer_key="sponsorship.now")])
        self.assertEqual(r["overall"], "PASS")

    def test_gated_null_answer_blocks_with_category(self):
        r = check([f("Expected salary", "90000", answer_key="salary.expected_min")])
        self.assertEqual(r["fields"][0]["reason"], "needs-answer:salary")
        self.assertEqual(r["needs"], ["salary"])

    def test_gated_absent_answer_never_fabricated(self):
        a = {"contact": {"first": "Jane"}}
        self.assertEqual(self.reason([f("Veteran status", "I am not a veteran")], answers=a), "needs-answer:veteran")
        self.assertEqual(self.reason([f("Do you have a security clearance?", "")], answers=a), "needs-answer:clearance")

    def test_gated_value_from_resume_is_refused(self):
        self.assertEqual(self.reason([f("Criminal history", "None", source="resume")], resume="None"), "needs-answer:criminal-history")

    def test_demographics_decline_policy_counts_as_explicit(self):
        self.assertEqual(check([f("Gender", "Decline to self-identify")])["overall"], "PASS")
        self.assertEqual(self.reason([f("Race", "Decline", )], answers={"contact": {}}), "needs-answer:demographics")

    def test_each_gated_category_keyword_recognised(self):
        cats = {"Do you need visa sponsorship": "sponsorship", "Disability status": "disability", "Ethnicity": "demographics",
                "Salary expectations": "salary", "Have you been convicted of a felony": "criminal-history",
                "Electronic signature": "legal-attestation", "Work authorization": "work-authorization"}
        for label, cat in cats.items():
            self.assertEqual(validator.gated_category(label, [c["category"] for c in GATES["gatedQuestions"]]), cat, label)

    def test_form_hash_ignores_values_and_changes_with_structure(self):
        a = [f("First name", "Jane")]
        b = [f("First name", "Someone Else")]
        self.assertEqual(validator.form_hash(a), validator.form_hash(b))
        self.assertEqual(validator.form_hash(a), validator.form_hash(a))
        self.assertNotEqual(validator.form_hash(a), validator.form_hash([f("First name", "Jane", required=False)]))
        self.assertNotEqual(validator.form_hash(a), validator.form_hash(a + [f("Phone", "555-0100")]))

    def test_load_gates_refuses_entry_without_source(self):
        bad = json.loads(json.dumps(GATES))
        bad["gatedQuestions"][0]["source"] = ""
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "g.json")
            for g, ok in ((GATES, True), (bad, False)):
                with open(p, "w", encoding="utf-8") as fh:
                    json.dump(g, fh)
                if ok:
                    validator.load_gates(p)
                else:
                    with self.assertRaises(ValueError):
                        validator.load_gates(p)

    def test_cli_exit_codes_and_json_answers(self):
        with tempfile.TemporaryDirectory() as d:
            for name, obj in (("s.json", [f("First name", "Jane")]), ("a.json", ANSWERS), ("g.json", GATES)):
                with open(os.path.join(d, name), "w", encoding="utf-8") as fh:
                    json.dump(obj, fh)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = validator.main(["--snapshot", os.path.join(d, "s.json"), "--answers", os.path.join(d, "a.json"), "--gates", os.path.join(d, "g.json")])
            self.assertEqual((code, json.loads(out.getvalue())["overall"]), (0, "PASS"))
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(validator.main(["--snapshot", os.path.join(d, "missing.json"), "--answers", "x", "--gates", "y"]), 2)

    def test_yaml_answers_load_with_or_without_pyyaml(self):
        with tempfile.TemporaryDirectory() as d:
            block = os.path.join(d, "block.yaml")
            with open(block, "w", encoding="utf-8") as fh:
                fh.write("contact:\n  first: Jane\n")
            self.assertEqual(validator.load_answers(block), {"contact": {"first": "Jane"}})  # same result on both parsers
            flow = os.path.join(d, "flow.yaml")
            with open(flow, "w", encoding="utf-8") as fh:
                fh.write("contact: {first: Jane}\n")
            try:
                import yaml  # noqa: F401
            except ImportError:  # the stdlib miniyaml reads the answers and refuses flow mappings
                with self.assertRaisesRegex(ValueError, "flow mappings"):
                    validator.load_answers(flow)
            else:
                self.assertEqual(validator.load_answers(flow), {"contact": {"first": "Jane"}})


BOOLS = {"contact": {"first": "Ann"}, "prefs": {"remote": True, "relocate": False}}
RIGHT_KEY = {"work-authorization": ("Are you legally authorized to work in the US?", "work_authorization.us", "Yes"),
             "sponsorship": ("Will you require sponsorship?", "sponsorship.now", "No"),
             "salary": ("Expected salary", "salary.expected_min", "90000"),
             "demographics": ("Gender", "demographics.gender", "Female"),
             "disability": ("Disability status", "disability.status", "No"),
             "veteran": ("Veteran status", "veteran.status", "No"),
             "criminal-history": ("Have you been convicted of a felony?", "criminal_history.convicted", "No"),
             "clearance": ("Do you hold a security clearance?", "clearance.level", "None"),
             "legal-attestation": ("I certify that the above is true", "legal.certify", "Yes")}
FULL = {"work_authorization": {"us": True}, "sponsorship": {"now": False}, "salary": {"expected_min": 90000},
        "demographics": {"gender": "Female"}, "disability": {"status": "No"}, "veteran": {"status": "No"},
        "criminal_history": {"convicted": False}, "clearance": {"level": "None"}, "legal": {"certify": True}}


class GatedAnswerKeyTest(unittest.TestCase):
    """C1: a gated field passes only from its own category's answer_key, never from any boolean leaf."""

    def test_C1_unrelated_boolean_leaves_never_answer_gated_questions(self):
        for label, value in (("Will you require sponsorship?", "No"), ("Are you legally authorized to work in the US?", "Yes"),
                             ("I certify that the above is true", "Yes")):
            r = check([f(label, value)], answers=BOOLS)
            self.assertEqual(r["overall"], "FAIL", label)
            self.assertTrue(r["fields"][0]["reason"].startswith(("needs-answer:", "attestation-needs-human")), label)

    def test_C1_key_from_another_category_or_namespace_is_refused(self):
        a = {**BOOLS, **FULL}
        for key in ("prefs.remote", "work_authorization.us", "sponsorshipx.now", "sponsorship", "../sponsorship.now", ""):
            r = check([f("Will you require sponsorship?", "No", answer_key=key)], answers=a)
            self.assertEqual(r["fields"][0]["reason"], "needs-answer:sponsorship", key)

    def test_C1_missing_null_empty_or_subtree_answer_needs_a_human(self):
        for ans in ({}, {"sponsorship": {"now": None}}, {"sponsorship": {"now": ""}}, {"sponsorship": {"now": "  "}},
                    {"sponsorship": {"now": {"a": 1}}}, {"sponsorship": None}):
            r = check([f("Will you require sponsorship?", "No", answer_key="sponsorship.now")], answers=ans)
            self.assertEqual(r["fields"][0]["reason"], "needs-answer:sponsorship", ans)
            self.assertEqual(r["needs"], ["sponsorship"])

    def test_C1_every_category_passes_from_its_own_key_and_fails_without_it(self):
        for cat, (label, key, value) in RIGHT_KEY.items():
            self.assertEqual(validator.gated_category(label, list(CATS)), cat, label)
            if cat == "legal-attestation":  # design decision (safer behaviour): an attestation is never passed from the answers file
                for k in (key, None):
                    r = check([f(label, value, **({"answer_key": k} if k else {}))], answers=FULL)
                    self.assertEqual((r["overall"], r["fields"][0]["reason"]), ("FAIL", "attestation-needs-human"), cat)
                continue
            self.assertEqual(check([f(label, value, answer_key=key)], answers=FULL)["overall"], "PASS", cat)
            r = check([f(label, value)], answers=FULL)  # same answers, but the filler named no key
            self.assertEqual(r["fields"][0]["reason"], f"needs-answer:{cat}", cat)

    def test_C1_wrong_value_for_the_right_key_is_still_refused(self):
        r = check([f("Will you require sponsorship?", "Yes", answer_key="sponsorship.now")], answers=FULL)
        self.assertEqual(r["fields"][0]["reason"], "value-not-in-answers")

    def test_C1_only_the_decline_policy_answers_demographics_without_a_key(self):
        a = {"eeo": {"policy": "decline_to_answer"}, "prefs": {"x": True}}
        self.assertEqual(check([f("Gender", "Prefer not to say")], answers=a)["overall"], "PASS")
        self.assertEqual(check([f("Gender", "Female")], answers=a)["fields"][0]["reason"], "needs-answer:demographics")
        self.assertEqual(check([f("Disability status", "Prefer not to say")], answers=a)["fields"][0]["reason"], "needs-answer:disability")

    def test_ungated_fields_keep_working_without_a_key(self):
        self.assertEqual(check([f("First name", "Jane")], answers=BOOLS | {"contact": {"first": "Jane"}})["overall"], "PASS")


class ClassifierTest(unittest.TestCase):
    """M3: keywords, label+name+options text, and a German and Spanish set."""

    def cat(self, text):
        return validator.gated_category(text, list(CATS))

    def test_M3_missing_keywords(self):
        cases = {"Are you on an H-1B visa?": "sponsorship", "Do you hold H1B status?": "sponsorship",
                 "Are you a visa holder?": "sponsorship", "Do you hold an OPT or STEM OPT?": "sponsorship",
                 "Do you have an Employment Authorization Document?": "work-authorization",
                 "Have you served in the armed forces?": "veteran", "Military status": "veteran",
                 "Have you ever been found guilty of a crime?": "criminal-history", "Were you convicted?": "criminal-history",
                 "Any felony charge?": "criminal-history", "Sex": "demographics", "Gender identity": "demographics",
                 "Race": "demographics", "Ethnicity": "demographics", "Preferred pronouns": "demographics",
                 "Do you have a security clearance?": "clearance"}
        for text, cat in cases.items():
            self.assertEqual(self.cat(text), cat, text)

    def test_M3_the_word_opt_in_ordinary_text_is_not_a_visa_question(self):
        self.assertIsNone(self.cat("Opt in to our newsletter"))

    def test_M3_german_and_spanish_keywords(self):
        cases = {"Haben Sie eine Arbeitserlaubnis?": "work-authorization", "Brauchen Sie ein Visum?": "sponsorship",
                 "Haben Sie Vorstrafen?": "criminal-history", "Tiene permiso de trabajo?": "work-authorization",
                 "Necesita visado?": "sponsorship", "Tiene antecedentes penales?": "criminal-history"}
        for text, cat in cases.items():
            self.assertEqual(self.cat(text), cat, text)

    def test_M3_name_and_option_text_are_read_too(self):
        for extra in ({"name": "do_you_need_sponsorship"}, {"options": ["Yes, I am a protected veteran", "No"]},
                      {"options": [{"label": "I have been convicted of a felony", "value": "1"}]}):
            r = check([f("Question 7", "Yes", **extra)], answers=BOOLS)
            self.assertTrue(r["fields"][0]["reason"].startswith("needs-answer:"), extra)


class ResumeUncheckedTest(unittest.TestCase):
    def test_M4_resume_value_without_resume_text_says_unchecked(self):
        r = check([f("Last employer", "ExampleCo", source="resume")])
        self.assertEqual((r["overall"], r["fields"][0]["reason"]), ("PASS", "resume-unchecked"))

    def test_M4_resume_value_with_resume_text_is_checked(self):
        r = check([f("Last employer", "ExampleCo", source="resume")], resume="Worked at ExampleCo")
        self.assertEqual(r["fields"][0]["reason"], "ok")


class LoadGatesTest(unittest.TestCase):
    """H5: the Python loader fails closed, in step with engine/lib/gates.lib.ps1."""

    def load(self, mutate):
        g = json.loads(json.dumps(GATES))
        mutate(g)
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "g.json")
            with open(p, "w", encoding="utf-8") as fh:
                json.dump(g, fh)
            return validator.load_gates(p)

    def test_valid_file_and_the_shipped_file_load(self):
        self.assertEqual(self.load(lambda g: None)["version"], 1)
        shipped = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "queue", "gates.json")
        self.assertTrue(validator.load_gates(shipped)["gatedQuestions"])

    def test_H5_each_defect_is_refused(self):
        def setp(path, value):
            def m(g):
                node = g
                for k in path[:-1]:
                    node = node[k]
                if value is DELETE:
                    del node[path[-1]]
                else:
                    node[path[-1]] = value
            return m
        DELETE = object()
        bad = {
            "gatedQuestions missing": setp(["gatedQuestions"], DELETE),
            "gatedQuestions empty": setp(["gatedQuestions"], []),
            "gatedQuestions not a list": setp(["gatedQuestions"], {"category": "salary", "source": "t"}),
            "gated entry without category": setp(["gatedQuestions", 0], {"source": "t"}),
            "gated entry without source": setp(["gatedQuestions", 0, "source"], " "),
            "gated entry a bare string": setp(["gatedQuestions", 0], "salary"),
            "enabled string": setp(["autoSubmit", "enabled"], "false"),
            "enabled missing": setp(["autoSubmit", "enabled"], DELETE),
            "enabled number": setp(["autoSubmit", "enabled"], 0),
            "verifier flag string": setp(["autoSubmit", "requireVerifierPass"], "true"),
            "verifier flag missing": setp(["autoSubmit", "requireVerifierPass"], DELETE),
            "minScore string": setp(["autoSubmit", "minScore"], "75"),
            "minScore bool": setp(["autoSubmit", "minScore"], True),
            "minScore missing": setp(["autoSubmit", "minScore"], DELETE),
            "minScore too high": setp(["autoSubmit", "minScore"], 101),
            "sites string": setp(["autoSubmit", "sites"], "greenhouse"),
            "sites empty": setp(["autoSubmit", "sites"], []),
            "sites with a number": setp(["autoSubmit", "sites"], ["greenhouse", 1]),
            "perHour string": setp(["caps", "perHour"], "2"),
            "perDay negative": setp(["caps", "perDay"], -1),
            "perCompanyPerWeek bool": setp(["caps", "perCompanyPerWeek"], True),
            "perHour float": setp(["caps", "perHour"], 1.5),
            "perDay missing": setp(["caps", "perDay"], DELETE),
            "excludedSites missing": setp(["excludedSites"], DELETE),
            "excludedSites not a list": setp(["excludedSites"], "linkedin.com"),
            "excludedSites entry without source": setp(["excludedSites"], [{"site": "linkedin.com"}]),
            "excludedCompanies not a list": setp(["excludedCompanies"], {}),
            "excludedCompanies entry without company": setp(["excludedCompanies"], [{"source": "t"}]),
            "frozenItems entry without source": setp(["frozenItems"], [{"id": "x"}]),
            "frozenItems missing": setp(["frozenItems"], DELETE),
            "sequencing missing": setp(["sequencing"], DELETE),
            "sequencing entry without after": setp(["sequencing"], [{"before": "a", "source": "t"}]),
            "version 2": setp(["version"], 2),
            "version missing": setp(["version"], DELETE),
            "updated not a date": setp(["updated"], "yesterday"),
        }
        for name, mutate in bad.items():
            with self.subTest(name):
                with self.assertRaises(ValueError):
                    self.load(mutate)

    def test_H5_an_entry_with_everything_loads(self):
        def m(g):
            g["excludedSites"] = [{"site": "linkedin.com", "source": "t"}]
            g["excludedCompanies"] = [{"company": "BadCo", "source": "t"}]
            g["frozenItems"] = [{"id": "x", "source": "t"}]
            g["sequencing"] = [{"before": "a", "after": "b", "source": "t"}]
        self.assertEqual(len(self.load(m)["excludedSites"]), 1)

    def test_gates_rule_set_a_float_minscore_a_blank_label_and_a_bom(self):
        # one rule set with gates.lib.ps1 (tests/py/test_gates_parity.py holds the full table)
        for name, mutate in (("minScore float", lambda g: g["autoSubmit"].update(minScore=75.5)),
                             ("minScore whole float", lambda g: g["autoSubmit"].update(minScore=75.0)),
                             ("hold without label", lambda g: g["holdMechanism"].pop("label")),
                             ("caps above int range", lambda g: g["caps"].update(perDay=2147483648))):
            with self.subTest(name), self.assertRaises(ValueError):
                self.load(mutate)
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "g.json")
            with open(p, "wb") as fh:
                fh.write(b"\xef\xbb\xbf" + json.dumps(GATES, indent=2).replace("\n", "\r\n").encode("utf-8"))
            self.assertEqual(validator.load_gates(p)["version"], 1)


class StrictValuesTest(unittest.TestCase):
    """Attestations always park; a Yes/No value and a resume value pass only against the answer or the resume text of THAT field."""
    SIGNED = {**ANSWERS, "legal": {"attestation_ok": True}}

    def one(self, field_, answers=ANSWERS, resume=None):
        r = check([field_], answers=answers, resume=resume)
        return r["fields"][0]["reason"], r

    def test_an_attestation_always_parks_whatever_the_answers_file_says(self):
        for label, value in (("I certify that the information above is true", "Yes"), ("I agree to the terms of use", "true"),
                             ("Electronic signature", "Jane Example"), ("I acknowledge the privacy notice", "Yes"),
                             ("I attest this is my own work", "Yes")):
            for key in (None, "legal.attestation_ok"):
                with self.subTest(label=label, key=key):
                    why, r = self.one(f(label, value, **({"answer_key": key} if key else {})), answers=self.SIGNED)
                    self.assertEqual((why, r["overall"], r["needs_human"]), ("attestation-needs-human", "FAIL", True))

    def test_a_required_empty_attestation_parks_and_an_optional_one_does_not(self):
        self.assertEqual(self.one(f("I certify the answers above", ""))[0], "attestation-needs-human")
        self.assertEqual(self.one(f("I certify the answers above", "", required=False))[1]["overall"], "PASS")

    def test_an_attestation_beats_a_bad_source_and_every_other_gated_reason(self):
        self.assertEqual(self.one(f("I certify the answers above", "Yes", source="model"), answers=self.SIGNED)[0], "attestation-needs-human")

    def test_yes_and_no_pass_only_for_the_named_boolean_answer(self):
        a = {"work_authorization": {"us": True}, "sponsorship": {"now": False}, "contact": {"first": "Jane"}}
        for value in ("Yes", "No", "yes", "true", "False"):
            with self.subTest(value):
                self.assertEqual(self.one(f("Do you enjoy our product?", value), answers=a)[0], "value-not-in-answers")
        self.assertEqual(self.one(f("Do you enjoy our product?", "Yes", answer_key="work_authorization.us"), answers=a)[0], "ok")
        self.assertEqual(self.one(f("Do you enjoy our product?", "No", answer_key="work_authorization.us"), answers=a)[0], "value-not-in-answers")
        self.assertEqual(self.one(f("Do you enjoy our product?", "No", answer_key="sponsorship.now"), answers=a)[0], "ok")

    def test_a_string_answer_that_reads_yes_still_passes_unkeyed(self):
        self.assertEqual(self.one(f("Referred by a friend?", "Yes"), answers={"custom": {"referral": "Yes"}})[0], "ok")

    def test_a_key_must_name_a_scalar_answer_never_a_whole_section(self):
        whole = str(ANSWERS["contact"]).lower()
        self.assertEqual(self.one(f("Anything else", whole, answer_key="contact"))[0], "value-not-in-answers")

    def test_a_resume_value_must_be_whole_words_of_the_resume_text(self):
        resume = "Worked at ExampleCo as an engineer. Skills: Python, SQL."
        for value in ("ExampleCo", "Python", "worked at exampleco", "SQL"):
            with self.subTest(value):
                self.assertEqual(self.one(f("Last employer", value, source="resume"), resume=resume)[0], "ok")
        for value in ("Co", "Example", "Pyth", "on", "ExampleCo Inc", "e"):
            with self.subTest(value):
                self.assertEqual(self.one(f("Last employer", value, source="resume"), resume=resume)[0], "value-not-in-resume")

    def test_a_resume_value_with_no_resume_text_is_unchecked_and_a_key_still_decides(self):
        self.assertEqual(self.one(f("Last employer", "ExampleCo", source="resume"))[0], "resume-unchecked")
        self.assertEqual(self.one(f("Last employer", "ExampleCo", source="resume", answer_key="contact.nope"), resume="ExampleCo")[0], "value-not-in-answers")


if __name__ == "__main__":
    unittest.main()
