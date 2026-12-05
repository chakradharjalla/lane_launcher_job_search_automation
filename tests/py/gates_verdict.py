"""Gates parity helper: the ONE table of gates documents both loaders must judge alike, plus the Python verdicts.

  python -I tests/py/gates_verdict.py --write DIR   write every document of the table to DIR, plus expected.txt (`<name> ok|bad`)
  python -I tests/py/gates_verdict.py DIR           print `<name> ok|bad` per *.json file in DIR, judged by validator.load_gates

tests/py/test_gates_parity.py checks the Python side against the expected column; tests/gates-parity.test.ps1 runs the PowerShell
loader (engine/lib/gates.lib.ps1) over the same files and asserts the verdicts are identical.
"""
import copy
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "engine" / "tools"))
import validator  # noqa: E402

CATS = ("work-authorization", "sponsorship", "salary", "demographics", "disability", "veteran",
        "criminal-history", "clearance", "legal-attestation")
BASE = {"version": 1, "updated": "2030-01-01", "holdMechanism": {"label": "hold", "source": "t"},
        "autoSubmit": {"enabled": False, "minScore": 75, "sites": ["greenhouse", "lever"], "requireVerifierPass": True, "source": "t"},
        "caps": {"perHour": 2, "perDay": 8, "perCompanyPerWeek": 1, "source": "t"},
        "excludedSites": [], "excludedCompanies": [], "frozenItems": [], "sequencing": [],
        "gatedQuestions": [{"category": c, "source": "t"} for c in CATS]}
DELETE = object()
BOM = b"\xef\xbb\xbf"


def build(mutate=None, bom=False, crlf=False, indent=2):
    g = copy.deepcopy(BASE)
    if mutate:
        mutate(g)
    text = json.dumps(g, indent=indent, ensure_ascii=False)
    data = (text.replace("\n", "\r\n") if crlf else text).encode("utf-8")
    return BOM + data if bom else data


def setp(*path, value):
    def m(g):
        node = g
        for k in path[:-1]:
            node = node[k]
        if value is DELETE:
            del node[path[-1]]
        else:
            node[path[-1]] = value
    return m


def _case():
    text = json.dumps(BASE)
    out = []
    ok = lambda name, data: out.append((name, data, "ok"))      # noqa: E731
    bad = lambda name, data: out.append((name, data, "bad"))    # noqa: E731

    # ---- valid, in every spelling a Windows editor may leave behind
    ok("valid-lf", build())
    ok("valid-crlf", build(crlf=True))
    ok("valid-bom-lf", build(bom=True))
    ok("valid-bom-crlf", build(bom=True, crlf=True))
    ok("valid-compact", text.encode("utf-8"))
    ok("valid-tabs", build(indent="\t"))
    ok("valid-shipped", (ROOT / "queue" / "gates.json").read_bytes())
    ok("valid-careful-example", (ROOT / "queue" / "gates.careful.example.json").read_bytes())
    ok("valid-extra-keys", build(lambda g: (g.update({"note": "x"}), g["caps"].update({"extra": 1}))))
    ok("valid-entries-everywhere", build(lambda g: g.update(
        excludedSites=[{"site": "linkedin.com", "reason": "tos", "source": "t"}], excludedCompanies=[{"company": "BadCo", "source": "t"}],
        frozenItems=[{"id": "j1", "source": "t"}], sequencing=[{"before": "a", "after": "b", "source": "t"}])))
    ok("valid-unicode-text", build(lambda g: g["holdMechanism"].update(label="höld ✓")))
    ok("valid-minscore-0", build(setp("autoSubmit", "minScore", value=0)))
    ok("valid-minscore-100", build(setp("autoSubmit", "minScore", value=100)))
    ok("valid-caps-zero", build(setp("caps", "perDay", value=0)))
    ok("valid-caps-int-max", build(setp("caps", "perDay", value=2147483647)))
    ok("valid-unknown-category", build(setp("gatedQuestions", value=[{"category": "weather", "source": "t"}])))
    ok("valid-one-gated-entry", build(setp("gatedQuestions", value=[{"category": "salary", "source": "t"}])))
    ok("valid-duplicate-key-last-wins", ('{"version": 2, ' + text[1:]).encode("utf-8"))

    # ---- syntax, encoding, shape of the whole file
    bad("empty-file", b"")
    bad("bom-only", BOM)
    bad("truncated", text[:-6].encode("utf-8"))
    bad("trailing-comma", (text[:-1] + ",}").encode("utf-8"))
    bad("comment", ("/* c */ " + text).encode("utf-8"))
    bad("single-quotes", text.replace('"', "'").encode("utf-8"))
    bad("two-documents", (text + text).encode("utf-8"))
    bad("array-root", b"[]")
    bad("null-root", b"null")
    bad("string-root", b'"gates"')
    bad("nan-number", build(setp("caps", "perDay", value=float("nan"))))
    bad("infinity-number", build(setp("autoSubmit", "minScore", value=float("inf"))))
    bad("nan-in-an-unused-key", build(lambda g: g.update(note=float("nan"))))
    bad("invalid-utf8", text.encode("utf-8").replace(b'"hold"', b'"h\xffold"', 1))
    bad("utf16-file", text.encode("utf-16"))
    bad("double-bom", BOM + build(bom=True))
    bad("case-variant-duplicate-key", ('{"Version": 1, ' + text[1:]).encode("utf-8"))
    bad("duplicate-key-last-wins-bad", (text[:-1] + ', "version": 2}').encode("utf-8"))
    bad("key-wrong-case", build(lambda g: g.update({"Caps": g.pop("caps")})))

    # ---- version and updated
    bad("version-2", build(setp("version", value=2)))
    bad("version-missing", build(setp("version", value=DELETE)))
    bad("version-string", build(setp("version", value="1")))
    bad("version-float", text.replace('"version": 1,', '"version": 1.0,').encode("utf-8"))
    bad("version-true", build(setp("version", value=True)))
    bad("updated-word", build(setp("updated", value="yesterday")))
    bad("updated-missing", build(setp("updated", value=DELETE)))
    bad("updated-number", build(setp("updated", value=20300101)))
    bad("updated-datetime", build(setp("updated", value="2030-01-01T10:00:00Z")))
    bad("updated-trailing-newline", build(setp("updated", value="2030-01-01\n")))
    bad("updated-non-ascii-digits", build(setp("updated", value="٢٠٣٠-٠١-٠١")))

    # ---- holdMechanism
    bad("hold-missing", build(setp("holdMechanism", value=DELETE)))
    bad("hold-null", build(setp("holdMechanism", value=None)))
    bad("hold-array", build(setp("holdMechanism", value=[])))
    bad("hold-no-label", build(setp("holdMechanism", "label", value=DELETE)))
    bad("hold-label-blank", build(setp("holdMechanism", "label", value="  ")))
    bad("hold-label-number", build(setp("holdMechanism", "label", value=5)))
    bad("hold-no-source", build(setp("holdMechanism", "source", value=DELETE)))
    bad("hold-source-blank", build(setp("holdMechanism", "source", value=" \t")))

    # ---- autoSubmit
    bad("auto-missing", build(setp("autoSubmit", value=DELETE)))
    bad("auto-not-object", build(setp("autoSubmit", value=[])))
    bad("auto-enabled-string", build(setp("autoSubmit", "enabled", value="false")))
    bad("auto-enabled-number", build(setp("autoSubmit", "enabled", value=0)))
    bad("auto-enabled-missing", build(setp("autoSubmit", "enabled", value=DELETE)))
    bad("auto-verifier-string", build(setp("autoSubmit", "requireVerifierPass", value="true")))
    bad("auto-verifier-missing", build(setp("autoSubmit", "requireVerifierPass", value=DELETE)))
    bad("auto-minscore-float", build(setp("autoSubmit", "minScore", value=75.5)))
    bad("auto-minscore-whole-float", text.replace('"minScore": 75', '"minScore": 75.0').encode("utf-8"))
    bad("auto-minscore-string", build(setp("autoSubmit", "minScore", value="75")))
    bad("auto-minscore-bool", build(setp("autoSubmit", "minScore", value=True)))
    bad("auto-minscore-101", build(setp("autoSubmit", "minScore", value=101)))
    bad("auto-minscore-negative", build(setp("autoSubmit", "minScore", value=-1)))
    bad("auto-minscore-missing", build(setp("autoSubmit", "minScore", value=DELETE)))
    bad("auto-sites-empty", build(setp("autoSubmit", "sites", value=[])))
    bad("auto-sites-string", build(setp("autoSubmit", "sites", value="greenhouse")))
    bad("auto-sites-blank-entry", build(setp("autoSubmit", "sites", value=["greenhouse", " "])))
    bad("auto-sites-number-entry", build(setp("autoSubmit", "sites", value=["greenhouse", 1])))
    bad("auto-source-missing", build(setp("autoSubmit", "source", value=DELETE)))
    bad("auto-source-blank", build(setp("autoSubmit", "source", value="  ")))
    bad("auto-source-number", build(setp("autoSubmit", "source", value=5)))

    # ---- caps
    bad("caps-missing", build(setp("caps", value=DELETE)))
    bad("caps-negative", build(setp("caps", "perDay", value=-1)))
    bad("caps-float", build(setp("caps", "perHour", value=1.5)))
    bad("caps-whole-float", text.replace('"perDay": 8', '"perDay": 8.0').encode("utf-8"))
    bad("caps-exponent", text.replace('"perDay": 8', '"perDay": 8e0').encode("utf-8"))
    bad("caps-string", build(setp("caps", "perHour", value="2")))
    bad("caps-bool", build(setp("caps", "perCompanyPerWeek", value=True)))
    bad("caps-missing-key", build(setp("caps", "perDay", value=DELETE)))
    bad("caps-too-big", build(setp("caps", "perDay", value=2147483648)))
    bad("caps-huge", build(setp("caps", "perDay", value=10 ** 30)))
    bad("caps-source-missing", build(setp("caps", "source", value=DELETE)))
    bad("caps-source-blank", build(setp("caps", "source", value="")))

    # ---- the lists
    for key, entry, need in (("excludedSites", {"site": "linkedin.com", "source": "t"}, "site"),
                             ("excludedCompanies", {"company": "BadCo", "source": "t"}, "company"),
                             ("frozenItems", {"id": "j1", "source": "t"}, "id"),
                             ("sequencing", {"before": "a", "after": "b", "source": "t"}, "before")):
        bad(f"{key}-missing", build(setp(key, value=DELETE)))
        bad(f"{key}-null", build(setp(key, value=None)))
        bad(f"{key}-object-not-list", build(setp(key, value=entry)))
        bad(f"{key}-string-entry", build(setp(key, value=["x"])))
        bad(f"{key}-null-entry", build(setp(key, value=[None])))
        bad(f"{key}-no-{need}", build(setp(key, value=[{k: v for k, v in entry.items() if k != need}])))
        bad(f"{key}-no-source", build(setp(key, value=[{k: v for k, v in entry.items() if k != "source"}])))
        bad(f"{key}-blank-source", build(setp(key, value=[{**entry, "source": "  "}])))
        bad(f"{key}-number-source", build(setp(key, value=[{**entry, "source": 7}])))
        bad(f"{key}-number-{need}", build(setp(key, value=[{**entry, need: 7}])))
    bad("sequencing-no-after", build(setp("sequencing", value=[{"before": "a", "source": "t"}])))
    bad("gated-empty", build(setp("gatedQuestions", value=[])))
    bad("gated-missing", build(setp("gatedQuestions", value=DELETE)))
    return out


def table():
    """[(file name, bytes, expected verdict)]"""
    return [(f"{name}.json", data, want) for name, data, want in _case()]


def verdict(path):
    try:
        validator.load_gates(path)
        return "ok"
    except (ValueError, OSError):
        return "bad"


def main(argv):
    if len(argv) == 3 and argv[1] == "--write":
        d = Path(argv[2])
        d.mkdir(parents=True, exist_ok=True)
        for name, data, _ in table():
            (d / name).write_bytes(data)
        (d / "expected.txt").write_text("".join(f"{n} {w}\n" for n, _, w in table()), encoding="utf-8")
        return 0
    if len(argv) == 2 and not argv[1].startswith("--"):
        for p in sorted(Path(argv[1]).glob("*.json")):
            print(f"{p.name} {verdict(p)}")
        return 0
    print("usage: gates_verdict.py --write DIR | DIR", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
