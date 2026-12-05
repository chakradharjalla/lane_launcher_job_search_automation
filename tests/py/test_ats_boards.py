import contextlib
import io
import json
import re
import sys
import unittest
from pathlib import Path
from unittest import mock
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "engine" / "tools"))
import ats_boards as boards  # noqa: E402
import ats_discover as ats  # noqa: E402

UA = "job-engine-discover/1.0 (+https://contact.example.org/about)"


def gh(n):
    return json.dumps({"jobs": [{"id": i, "title": "Engineer", "absolute_url": f"https://jobs.example.com/{i}",
                                 "location": {"name": "Remote"}} for i in range(n)]}).encode()


class Fake:
    def __init__(self, routes):
        self.routes, self.calls = routes, []

    def __call__(self, url):
        self.calls.append(url)
        r = self.routes[re.search(r"/(?:boards|postings|job-board)/([^/?]+)", urlsplit(url).path).group(1)]
        if isinstance(r, Exception):
            raise r
        return r


class AtsBoardsTest(unittest.TestCase):
    def setUp(self):
        for target in ("socket.socket", "socket.create_connection", "socket.getaddrinfo"):
            p = mock.patch(target, side_effect=AssertionError("network used in a test"))
            p.start()
            self.addCleanup(p.stop)
        self.sleeps, self.events = [], []

    def verify(self, fake, specs):
        self.events = []
        return boards.verify(specs, fake, self.sleeps.append, self.events.append)

    def test_a_listing_is_ok_with_its_count_and_an_empty_one_is_flagged(self):
        fake = Fake({"acme": (200, gh(3)), "quiet": (200, gh(0))})
        out = self.verify(fake, ["greenhouse:acme", "greenhouse:quiet"])
        self.assertEqual([(e["board"], e["ok"], e["listed"]) for e in self.events], [("greenhouse:acme", True, 3), ("greenhouse:quiet", True, 0)])
        self.assertEqual(self.events[1]["note"], "answers but lists no jobs")
        self.assertEqual((out["ok"], out["failed"]), (2, 0))

    def test_a_missing_board_and_a_transport_error_fail_without_stopping(self):
        fake = Fake({"gone": (404, b""), "boom": ats.FetchError("timeout"), "acme": (200, gh(1)), "junk": (200, b"not json")})
        out = self.verify(fake, ["greenhouse:gone", "greenhouse:boom", "greenhouse:junk", "greenhouse:acme"])
        self.assertEqual([(e["board"], e["ok"]) for e in self.events],
                         [("greenhouse:gone", False), ("greenhouse:boom", False), ("greenhouse:junk", False), ("greenhouse:acme", True)])
        self.assertEqual(self.events[0]["reason"], "http 404")
        self.assertEqual((out["ok"], out["failed"]), (1, 3))

    def test_it_pauses_between_requests_never_under_the_discover_minimum(self):
        self.verify(Fake({"a": (200, gh(1)), "b": (200, gh(1)), "c": (200, gh(1))}), ["greenhouse:a", "greenhouse:b", "greenhouse:c"])
        self.assertEqual(self.sleeps, [ats.MIN_PAUSE, ats.MIN_PAUSE])

    def test_a_rate_limit_or_block_stops_the_whole_check(self):
        fake = Fake({"a": (429, b""), "b": (200, gh(1))})
        with self.assertRaises(ats.HardStop):
            self.verify(fake, ["greenhouse:a", "greenhouse:b"])
        self.assertEqual(len(fake.calls), 1)

    def test_bad_specs_duplicates_and_too_many_are_refused_before_any_request(self):
        fake = Fake({})
        for bad in (["workday:acme"], ["greenhouse:"], ["greenhouse:a", "greenhouse:a"], [f"greenhouse:b{i}" for i in range(boards.MAX_BOARDS + 1)], []):
            with self.assertRaises(ValueError):
                self.verify(fake, bad)
        self.assertEqual(fake.calls, [])

    def test_the_cli_needs_a_contact_in_the_user_agent_and_prints_json_lines(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(boards.main(["verify", "--user-agent", "no-contact-here-at-all", "greenhouse:acme"]), 2)
            code = boards.main(["verify", "--user-agent", UA, "greenhouse:acme"], fetch=Fake({"acme": (200, gh(2))}), sleep=self.sleeps.append)
        lines = [json.loads(l) for l in out.getvalue().splitlines() if l.strip()]
        self.assertEqual(code, 0)
        self.assertEqual([l["event"] for l in lines], ["error", "board", "summary"])
        self.assertEqual(lines[1]["listed"], 2)


if __name__ == "__main__":
    unittest.main()
