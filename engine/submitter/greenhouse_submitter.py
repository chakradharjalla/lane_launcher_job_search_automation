#!/usr/bin/env python3
"""The submitter: the one program that clicks Submit, and nothing else.

The door (engine/door/apply_door.py) runs the command named in <home>/state/submitter.txt as

    <command> -- <job id> <form hash>

and allows it 600 seconds. Exit 0 means "submitted". Any other exit, a timeout or a failure to start is
`submit-ambiguous`: the door leaves the job needs-human and never retries it. That contract is why this
program makes exactly ONE attempt and never loops a click.

What one attempt does:
  1. reads the packet the apply-run/verify step built at <home>/staging/<job>/submit-packet.json
     (the job URL, the pinned form hash, the answers to type and the file paths to upload);
  2. refuses unless the packet's job id and form hash match the arguments, the URL is https on an
     allowed ATS host (Greenhouse, Lever or Ashby), and the ledger's row for the job still has
     that URL and is pre-submit;
  3. opens the page in the dedicated Chrome/Edge window over the loopback DevTools port;
  4. types every packet field and uploads the résumé, deterministically (no model is called);
  5. re-reads the live form and refuses if its hash differs from the pinned one;
  6. clicks Submit ONCE and waits for a confirmation page or text;
  7. writes a receipt and evidence (full-page screenshot + confirmation text) under
     <home>/receipts/<job>/<UTC timestamp>/, ALWAYS, whether it submitted, was ambiguous or refused.

Refusals park the job for a person. A captcha, a sign-in page, a second step, an error banner or no
confirmation are all "ambiguous": exit non-zero, write the receipt, stop. Nothing is ever retried here.

Usage:  python -I engine/submitter/greenhouse_submitter.py -- JOB_ID FORM_HASH
Env:    JOBPILOT_HOME (default ~/.jobpilot), JOBPILOT_BROWSER_PORT (default 9222).
Exit:   0 submitted, 1 ambiguous/refused (receipt written), 2 usage, 3 nothing to do safely.
"""
import argparse
import json
import os
import re
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import quote, urlsplit

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import cdp  # noqa: E402
import ledger  # noqa: E402
import validator  # noqa: E402

SUBMITTER_NAME = "ats-cdp/1.0"   # file keeps its original name for path compatibility; hosts cover Greenhouse, Lever, Ashby
ALLOWED_HOSTS = ("job-boards.greenhouse.io", "boards.greenhouse.io", "jobs.lever.co", "jobs.ashbyhq.com")
JOB_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]*")
FORM_HASH_RE = re.compile(r"[0-9a-f]{8,64}")
PRE_SUBMIT_STATUSES = ("queued", "filled", "validated")


def ready_for_the_click(conn, row):
    """Whether the ledger lets a submit start now (#23). The door writes needs-human (\"submit started\") BEFORE it calls the submitter, so that status
    counts too, but only while the job's current application is still validated: the door marks it needs-human only after a failed attempt."""
    if row["status"] in PRE_SUBMIT_STATUSES:
        return True
    app = ledger.current_application(conn, row["id"]) if row["status"] == "needs-human" else None
    return bool(app) and app["status"] == "validated"
CONFIRM_RE = re.compile(r"thank you|thanks for applying|application (?:has been |was )?(?:submitted|received)|"
                        r"we(?:'ve| have) received your application|successfully (?:submitted|applied)|"
                        r"you(?:'ve| have) (?:successfully )?applied", re.I)
LOGIN_RE = re.compile(r"sign in to (?:continue|apply)|log in to (?:continue|apply)|create an account", re.I)
ERROR_RE = re.compile(r"please (?:fix|complete|correct)|is required|something went wrong|"
                      r"there (?:was|were) (?:a |an )?(?:problem|error)|failed to submit|submission failed|could not submit", re.I)
MAX_PAGE_TEXT = 20000


class Refused(Exception):
    """A check said no before anything was typed. Nothing is clicked."""


class Ambiguous(Exception):
    """The page did not clearly confirm a submission. Never retried."""


def home_dir():
    return Path(os.environ.get("JOBPILOT_HOME") or Path.home() / ".jobpilot")


def staging_dir(home, job_id):
    return Path(home) / "staging" / job_id.replace(":", "_")


def receipt_dir(home, job_id):
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    base = Path(home) / "receipts" / job_id.replace(":", "_") / stamp
    n = 1
    while base.exists():
        n += 1
        base = base.with_name(f"{stamp}-{n}")
    base.mkdir(parents=True, exist_ok=True)
    return base


def _host(url):
    try:
        u = urlsplit(url or "")
        return (u.hostname or "").lower().rstrip("."), u.scheme, u.port
    except ValueError:
        return "", "", None


def allowed_url(url):
    """https on an ATS application host. A loopback page is allowed ONLY when the test switch is on.
    Userinfo (`@`) is refused, matching build_packet: the host must be the whole authority."""
    host, scheme, port = _host(url)
    if scheme != "https" or port not in (None, 443) or "@" in (url or ""):
        return False
    if host in ALLOWED_HOSTS:
        return True
    return os.environ.get("JOBPILOT_SUBMITTER_TEST_LOCAL") == "1" and cdp.is_loopback(host)


GREENHOUSE_ID_RE = re.compile(r"greenhouse:([A-Za-z0-9._-]+):([A-Za-z0-9._-]+)")
GREENHOUSE_FORM = "https://job-boards.greenhouse.io/embed/job_app?for={token}&token={jid}"


def form_url(job_id, url):
    """The page a Greenhouse application is actually filled on: the board's embed form, which is the form itself.

    Two reasons, both measured on 2026-12-05. A board's API often links the company's own careers page (…?gh_jid=…), whose host
    is not an allowed ATS host even though the form is Greenhouse's. And a job-boards.greenhouse.io/<board>/jobs/<id> page is
    the posting, with an Apply control, not the form: a free model read it, found one submit button and reported the form ready
    with nothing typed (the bridge refused it as nothing-entered). The embed page for the same board answers 200 with
    `<form id="application-form">` and the real field names. Any posting that is not a Greenhouse id is returned unchanged."""
    m = GREENHOUSE_ID_RE.fullmatch((job_id or "").strip())
    if not m:
        return url
    return GREENHOUSE_FORM.format(token=quote(m.group(1)), jid=quote(m.group(2)))


def load_packet(home, job_id):
    p = staging_dir(home, job_id) / "submit-packet.json"
    if not p.is_file():
        raise Refused(f"no submit packet at {p} (build it with engine/tools/build_packet.py)")
    try:
        packet = json.loads(p.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise Refused(f"the submit packet is unreadable ({type(e).__name__})") from None
    if not isinstance(packet, dict):
        raise Refused("the submit packet is not a JSON object")
    return packet


def check_packet(packet, job_id, form_hash, conn=None):
    """Every pre-flight check. Raises Refused with a plain reason."""
    if packet.get("job_id") != job_id:
        raise Refused("the packet was built for another job")
    if packet.get("form_hash") != form_hash:
        raise Refused("the packet's form hash does not match the one the door pinned")
    if not FORM_HASH_RE.fullmatch(str(form_hash or "")):
        raise Refused("the form hash is not in the allowed form")
    url = form_url(job_id, packet.get("url"))   # a company-hosted Greenhouse link is filled on Greenhouse's embed form
    if not allowed_url(url):
        raise Refused("the packet's URL is not an allowed ATS https page")
    fields = packet.get("fields")
    if not isinstance(fields, list) or not fields or not all(isinstance(f, dict) for f in fields):
        raise Refused("the packet has no usable field list")
    if validator.form_hash(fields) != form_hash:
        raise Refused("the packet's fields do not hash to the pinned form hash")
    if conn is not None:
        row = conn.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
        if row is None:
            raise Refused("the job is not in the ledger")
        if form_url(job_id, row["url"] or "") != url:
            raise Refused("the packet's URL is not the ledger's URL for this job")
        if not ready_for_the_click(conn, row):
            raise Refused(f"the job is {row['status']}, not ready to submit")
    files = packet.get("files") or {}
    if not isinstance(files, dict):
        raise Refused("the packet's files entry is not an object")
    for name, path in files.items():
        if not isinstance(path, str) or not path:
            raise Refused(f"the packet names no file for {name}")
        fp = Path(path)
        if not fp.is_file():
            raise Refused(f"the packet's {name} file does not exist")
        if not _inside(fp.resolve(), Path(home_dir()).resolve()):
            raise Refused(f"the packet's {name} file is outside the private home folder")
    packet["url"] = url   # the page opened is the one the form lives on, even for a packet built before this mapping existed
    return packet


def _inside(path, folder):
    try:
        path.relative_to(folder)
        return True
    except ValueError:
        return False


# ---------------------------------------------------------------- the page
EXTRACT_JS = r"""
(() => {
  const text = (el) => (el ? (el.innerText || el.textContent || '') : '');
  const labelOf = (el) => {
    try {
      if (el.labels && el.labels.length) return text(el.labels[0]);
      const aria = el.getAttribute('aria-label'); if (aria) return aria;
      if (el.id) {
        const l = document.querySelector('label[for="' + CSS.escape(el.id) + '"]');
        if (l) return text(l);
      }
      const wrap = el.closest('label'); if (wrap) return text(wrap);
      const near = el.parentElement ? el.parentElement.querySelector('label') : null;
      if (near) return text(near);
    } catch (e) {}
    return '';
  };
  const els = Array.from(document.querySelectorAll('input, textarea, select'));
  return els.filter(e => !['hidden','submit','button','reset','image'].includes((e.type||'').toLowerCase()))
    .map(e => ({
      label: labelOf(e).replace(/\s+/g, ' ').trim().slice(0, 200),
      name: (e.name || e.id || '').slice(0, 200),
      type: (e.tagName.toLowerCase() === 'select' ? 'select' : (e.type || e.tagName.toLowerCase())),
      required: !!(e.required || e.getAttribute('aria-required') === 'true'),
      value: (e.type === 'checkbox' || e.type === 'radio') ? (e.checked ? 'true' : '') : (e.value || ''),
      disabled: !!e.disabled
    }));
})()
"""

PAGE_STATE_JS = r"""
(() => ({
  href: location.href,
  text: ((document.body && document.body.innerText) || '').slice(0, 20000),
  password: !!document.querySelector('input[type="password"]'),
  captcha: !!document.querySelector('iframe[src*="recaptcha"], iframe[src*="hcaptcha"], .g-recaptcha, #captcha')
}))()
"""


def fill_js(field):
    """One field, with the native setter so a React form notices the change."""
    spec = json.dumps({"name": field.get("name") or "", "value": field.get("value"), "type": field.get("type") or ""})
    return r"""
(() => {
  const f = %s;
  let els = [];
  if (f.name) {
    try { els = Array.from(document.querySelectorAll('[name="' + CSS.escape(f.name) + '"]')); } catch (e) {}
    if (!els.length) { const e = document.getElementById(f.name); if (e) els = [e]; }
  }
  if (!els.length) return { ok: false, why: 'not-found' };
  const val = f.value == null ? '' : String(f.value);
  const t = (f.type || '').toLowerCase();
  if (t === 'radio') {
    const hit = els.find(e => String(e.value) === val);
    if (!hit) return { ok: false, why: 'no-matching-option' };
    hit.checked = true; hit.dispatchEvent(new Event('input', {bubbles:true})); hit.dispatchEvent(new Event('change', {bubbles:true}));
    return { ok: true };
  }
  const el = els[0];
  if (t === 'checkbox') {
    const on = !(val === '' || val === 'false' || val === '0' || val == null);
    if (el.checked !== on) { el.checked = on; el.dispatchEvent(new Event('input', {bubbles:true})); el.dispatchEvent(new Event('change', {bubbles:true})); }
    return { ok: true };
  }
  if (t === 'file') return { ok: false, why: 'file-goes-through-cdp' };
  if (el.tagName.toLowerCase() === 'select') {
    let opt = Array.from(el.options).find(o => o.value === val) || Array.from(el.options).find(o => (o.text||'').trim() === val.trim());
    if (!opt) return { ok: false, why: 'no-matching-option' };
    el.value = opt.value; el.dispatchEvent(new Event('input', {bubbles:true})); el.dispatchEvent(new Event('change', {bubbles:true}));
    return { ok: true };
  }
  const proto = Object.getPrototypeOf(el);
  const desc = Object.getOwnPropertyDescriptor(proto, 'value');
  if (desc && desc.set) desc.set.call(el, val); else el.value = val;
  el.dispatchEvent(new Event('input', {bubbles:true}));
  el.dispatchEvent(new Event('change', {bubbles:true}));
  el.dispatchEvent(new Event('blur', {bubbles:true}));
  return { ok: true };
})()
""" % spec


CLICK_JS = r"""
(() => {
  const txt = (e) => ((e.innerText || e.value || '') + '').replace(/\s+/g, ' ').trim().toLowerCase();
  const cands = Array.from(document.querySelectorAll('button, input[type="submit"], a[role="button"], #submit_app'));
  const btn = cands.find(e => !e.disabled && !e.hidden && /submit (?:my )?application|submit application|apply now|submit/.test(txt(e)));
  if (!btn) return { ok: false, why: 'no-submit-control' };
  btn.scrollIntoView({block: 'center'});
  btn.click();
  return { ok: true, label: txt(btn).slice(0, 80), id: btn.id || '' };
})()
"""


def set_file(cdp_, name, path):
    """Upload one file through the DOM domain (a file input cannot be filled by script)."""
    cdp_.call("DOM.enable")
    doc = cdp_.call("DOM.getDocument", {"depth": -1})
    root = (doc.get("root") or {}).get("nodeId")
    if not root:
        raise Ambiguous("the page has no DOM root")
    sel = f'input[type="file"][name="{name}"]'
    node = cdp_.call("DOM.querySelector", {"nodeId": root, "selector": sel})
    nid = node.get("nodeId")
    if not nid:  # Greenhouse names its upload input differently by job; fall back to the only file input
        node = cdp_.call("DOM.querySelector", {"nodeId": root, "selector": 'input[type="file"]'})
        nid = node.get("nodeId")
    if not nid:
        raise Ambiguous("the page has no file input for the résumé")
    cdp_.call("DOM.setFileInputFiles", {"files": [str(path)], "nodeId": nid})


def page_state(page):
    st = page.evaluate(PAGE_STATE_JS)
    if not isinstance(st, dict):
        raise Ambiguous("the page did not report its state")
    return st


def wait_ready(page, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if page.evaluate("document.readyState") == "complete":
                return
        except cdp.CDPError:
            pass
        time.sleep(0.4)
    raise Ambiguous("the page did not finish loading")


def confirm_or_fail(page, before_href, seconds=60, poll=1.0):
    """A confirmation is a success page/text. An error, a sign-in page or silence is ambiguous."""
    deadline = time.monotonic() + seconds
    last = None
    while time.monotonic() < deadline:
        st = page_state(page)
        last = st
        text = st.get("text") or ""
        if st.get("password") or st.get("captcha") or LOGIN_RE.search(text):
            raise Ambiguous("a sign-in page or captcha appeared after Submit")
        if CONFIRM_RE.search(text):
            return {"href": st.get("href"), "text": text}
        if ERROR_RE.search(text):
            raise Ambiguous("the page shows an error after Submit")
        time.sleep(poll)
    href = (last or {}).get("href")
    raise Ambiguous(f"no confirmation within {seconds}s (page is {href or before_href})")


def screenshot(page, path):
    try:
        r = page.call("Page.captureScreenshot", {"format": "png"}, timeout=20)
        data = r.get("data")
        if data:
            import base64
            Path(path).write_bytes(base64.b64decode(data))
            return True
    except (cdp.CDPError, ValueError):
        pass
    return False


def write_receipt(folder, job_id, form_hash, packet, status, reason="", confirmation=None, shot=False, note="", submitter=SUBMITTER_NAME):
    conf = (confirmation or {}).get("text") or ""
    Path(folder / "confirmation.txt").write_text(conf[:MAX_PAGE_TEXT], encoding="utf-8", newline="\n")
    receipt = {
        "submitter": submitter,
        "job_id": job_id,
        "form_hash": form_hash,
        "status": status,
        "reason": reason,
        "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "company": packet.get("company", "") if isinstance(packet, dict) else "",
        "title": packet.get("title", "") if isinstance(packet, dict) else "",
        "url": packet.get("url", "") if isinstance(packet, dict) else "",
        "confirmation_href": (confirmation or {}).get("href", ""),
        "evidence": {"screenshot": "shot.png" if shot else "", "confirmation_text": "confirmation.txt"},
        "note": note,
    }
    Path(folder / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8", newline="\n")
    return receipt


def append_log(home, line):
    p = Path(home) / "logs" / "submitter.log"
    p.parent.mkdir(parents=True, exist_ok=True)
    with open(p, "a", encoding="utf-8", newline="\n") as fh:
        fh.write(datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") + "|" + line.replace("\n", " ") + "\n")


def attempt(home, job_id, form_hash, conn=None, page_open=None, port=None):
    """One attempt. Returns (exit code, receipt). Always writes a receipt when the job id is usable."""
    if not JOB_ID_RE.fullmatch(job_id or "") or not FORM_HASH_RE.fullmatch(form_hash or ""):
        return 2, None
    folder = receipt_dir(home, job_id)
    packet = {}
    status, reason, confirmation, shot = "ambiguous", "", None, False
    page = tid = None
    try:
        state = Path(home) / "state"
        if (state / "apply-off.txt").exists() or (state / "engine-off.txt").exists():
            raise Refused("the apply kill switch is on")
        packet = load_packet(home, job_id)
        check_packet(packet, job_id, form_hash, conn)
        port = port or int(os.environ.get("JOBPILOT_BROWSER_PORT") or 9222)
        cdp.browser_version(port)  # fail before touching a page when the window is not up
        if page_open is None:
            page, tid = cdp.open_page(port, packet["url"])
        else:
            page = page_open(packet["url"])
        page.call("Page.enable")
        page.call("Runtime.enable")
        wait_ready(page)
        st = page_state(page)
        if st.get("password") or LOGIN_RE.search(st.get("text") or ""):
            raise Refused("the page asks you to sign in; sign in by hand in the dedicated window")
        if st.get("captcha"):
            raise Ambiguous("a captcha is on the page")
        live = page.evaluate(EXTRACT_JS)
        if not isinstance(live, list):
            raise Ambiguous("the page did not list its form fields")
        if validator.form_hash(live) != form_hash:
            raise Refused("the live form is not the form that was validated (form-changed)")
        for f in packet["fields"]:
            t = (f.get("type") or "").lower()
            name = f.get("name") or ""
            if t == "file":
                set_file(page, name, (packet.get("files") or {}).get(name) or "")
                continue
            r = page.evaluate(fill_js(f))
            if not isinstance(r, dict) or not r.get("ok"):
                why = (r or {}).get("why") if isinstance(r, dict) else "no-answer"
                raise Ambiguous(f"could not fill {name or f.get('label')}: {why}")
        again = page.evaluate(EXTRACT_JS)
        if not isinstance(again, list) or validator.form_hash(again) != form_hash:
            raise Refused("the form changed while it was being filled")
        before = page.evaluate("location.href")
        clicked = page.evaluate(CLICK_JS)
        if not isinstance(clicked, dict) or not clicked.get("ok"):
            raise Ambiguous("no enabled Submit control was found")
        confirmation = confirm_or_fail(page, before)
        status, reason = "submitted", ""
    except Refused as e:
        status, reason = "refused", str(e)
    except Ambiguous as e:
        status, reason = "ambiguous", str(e)
    except cdp.CDPError as e:
        status, reason = "ambiguous", f"browser: {e}"
    except Exception as e:  # noqa: BLE001 - any surprise is ambiguity, never a retry
        status, reason = "ambiguous", f"{type(e).__name__}: {e}"
    finally:
        if page is not None:
            shot = screenshot(page, folder / "shot.png")
            try:
                page.close()
            except Exception:
                pass
        if tid:
            cdp.close_page(int(os.environ.get("JOBPILOT_BROWSER_PORT") or 9222), tid)
    receipt = write_receipt(folder, job_id, form_hash, packet, status, reason, confirmation, shot,
                            note="receipt and evidence for one submit attempt (never retried)")
    append_log(home, f"{job_id}|{form_hash[:8]}|{status}|{reason}")
    return (0 if status == "submitted" else 1), receipt


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if "--" in argv:  # the door calls: <command> -- <job id> <form hash>
        i = argv.index("--")
        rest = argv[i + 1:]
    else:
        rest = argv
    p = argparse.ArgumentParser(prog="greenhouse_submitter.py", add_help=True)
    p.add_argument("job_id")
    p.add_argument("form_hash")
    try:
        a = p.parse_args(rest)
    except SystemExit as e:
        return 2 if e.code else 0
    home = home_dir()
    conn = None
    try:
        conn = ledger.connect(home)
    except Exception:  # noqa: BLE001 - the packet checks still run; the ledger cross-check is skipped
        conn = None
    try:
        code, receipt = attempt(home, a.job_id, a.form_hash, conn=conn)
    finally:
        if conn is not None:
            conn.close()
    if receipt:
        print(f"{receipt['status'].upper()} {a.job_id}: {receipt.get('reason') or 'confirmed'}")
    return code


if __name__ == "__main__":
    sys.exit(main())
