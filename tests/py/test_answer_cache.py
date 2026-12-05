import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools"))
import answer_cache  # noqa: E402


class AnswerCacheTest(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.addCleanup(self._t.cleanup)
        self.home = self._t.name

    def test_miss_then_put_then_hit(self):
        self.assertEqual(answer_cache.get(self.home, "Why us?"), {"hit": False})
        answer_cache.put(self.home, "Why us?", None, "Because.", "custom")
        self.assertEqual(answer_cache.get(self.home, "Why us?"), {"hit": True, "answer": "Because.", "source": "custom"})

    def test_key_ignores_case_punctuation_and_spacing(self):
        self.assertEqual(answer_cache.cache_key("Why  us?!", None), answer_cache.cache_key("why us", None))

    def test_option_list_changes_the_key_but_order_does_not(self):
        k = lambda o: answer_cache.cache_key("Level?", o)
        self.assertEqual(k(["Junior", "Senior"]), k(["senior", "junior"]))
        self.assertNotEqual(k(["Junior", "Senior"]), k(["Junior", "Lead"]))
        self.assertNotEqual(k(["Junior"]), k(None))

    def test_same_question_other_options_is_a_miss(self):
        answer_cache.put(self.home, "Level?", ["a", "b"], "a", "answers")
        self.assertFalse(answer_cache.get(self.home, "Level?", ["a", "c"])["hit"])

    def test_untraceable_source_refused(self):
        with self.assertRaises(ValueError):
            answer_cache.put(self.home, "q", None, "a", "model")

    def test_stored_under_state_folder(self):
        answer_cache.put(self.home, "q", None, "a", "custom")
        self.assertTrue(os.path.isfile(os.path.join(self.home, "state", "answer-cache.json")))


if __name__ == "__main__":
    unittest.main()
