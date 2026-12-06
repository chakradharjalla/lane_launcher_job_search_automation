import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools"))
import field_mapper  # noqa: E402
import validator  # noqa: E402

ANSWERS = {"contact": {"first": "Jane", "last": "Doe", "email": "jane@example.com", "phone": "555-0100", "city": "Springfield", "state": "IL"},
           "links": {"linkedin": "https://linkedin.example/in/jane", "github": None},
           "availability": {"start_date": "2 weeks after offer"}}


def fld(label):
    return {"label": label, "name": label, "type": "text", "required": True}


class FieldMapperTest(unittest.TestCase):
    def mapped(self, label):
        r = field_mapper.map_fields([fld(label)], ANSWERS)
        return r["mapped"][0] if r["mapped"] else None

    def test_standard_fields_map_with_source_and_key(self):
        cases = {"First Name": "Jane", "Last name *": "Doe", "Email address": "jane@example.com", "Phone number": "555-0100",
                 "LinkedIn profile": "https://linkedin.example/in/jane", "City": "Springfield",
                 "When can you start?": "2 weeks after offer"}
        for label, want in cases.items():
            m = self.mapped(label)
            self.assertEqual((m["value"], m["source"]), (want, "answers"), label)
            self.assertTrue(m["answer_key"])

    def test_city_state_label_composes_both_parts(self):
        r = field_mapper.map_fields([fld("Location (city, state)")], ANSWERS)
        m = r["mapped"][0]
        self.assertEqual(m["value"], "Springfield, IL")
        self.assertIsNone(m["answer_key"])  # composed value: no single answers key; validator traces it via explicit_values
        gates = {"gatedQuestions": []}
        self.assertEqual(validator.validate(r["mapped"], ANSWERS, gates)["overall"], "PASS")
        self.assertEqual(self.mapped("City")["value"], "Springfield")  # plain city label unchanged

    def test_null_answer_stays_unmapped(self):
        r = field_mapper.map_fields([fld("GitHub URL")], ANSWERS)
        self.assertEqual((r["mapped"], len(r["unmapped"])), ([], 1))

    def test_unknown_and_gated_labels_are_the_remainder(self):
        r = field_mapper.map_fields([fld("Why do you want this job?"), fld("Expected salary"), fld("First name")], ANSWERS)
        self.assertEqual([f["label"] for f in r["unmapped"]], ["Why do you want this job?", "Expected salary"])
        self.assertEqual(len(r["mapped"]), 1)

    def test_mapped_output_passes_the_validator(self):
        gates = {"gatedQuestions": []}
        fields = [fld("First name"), fld("Email")]
        r = validator.validate(field_mapper.map_fields(fields, ANSWERS)["mapped"], ANSWERS, gates)
        self.assertEqual(r["overall"], "PASS")


if __name__ == "__main__":
    unittest.main()
