#!/usr/bin/env python3
r"""miniyaml: a small, SAFE parser for the YAML subset the profile files use. Standard library only.

It exists so answers.yaml needs no `pip install` (PyYAML fails to install on a Mac whose Python is externally managed).
validator.load_answers uses PyYAML when it is importable and this module otherwise.

Supported (everything else is refused with ValueError):
  - comments (`# ...` on its own line, or after a space at the end of a value), blank lines, CRLF, a leading BOM;
  - nested mappings by indentation with SPACES only (any consistent step), `key: value`, quoted keys;
  - scalars: "double quoted" (escapes \\ \" \n \t \r \0 \xHH \uHHHH ...), 'single quoted' ('' is a quote), bare strings,
    integers (-7, +3, 0), floats (4.0, -0.25, .5), true / false / null / ~ in any letter case;
  - lists: block `- item` lines (also at the same indent as their key) and inline `[a, b, "c, d"]` lists of scalars.
Not supported, each refused with `answers.yaml line N: <what>; keep it to simple 'key: value' lines`:
  anchors (&) and aliases (*), tags (!), `---` multi-document files, flow mappings ({}), block scalars (| and >), tabs,
  duplicate keys, `? ` keys, unterminated quotes, inconsistent indentation, lists of mappings, nested lists, more than 12 levels,
  a file over 200 KB.
Deliberate differences from PyYAML (YAML 1.1):
  - yes / no / on / off / y / n stay STRINGS. Write true or false.
  - a number with a leading zero (02134, 0123) stays a string; underscores (1_000), hex, octal, 1e5, .inf, .nan and
    dates (2026-12-04) are strings too. Quote anything where the exact text matters (zip codes, phone numbers, versions).
An error never quotes the file: it says the line number and what is unsupported, nothing else (the file holds personal data).
"""
import re

MAX_BYTES = 200_000
MAX_DEPTH = 12
_TAIL = "keep it to simple 'key: value' lines"
_BAD_INDENT = "the indentation is not consistent with the lines above (or a list and 'key: value' lines are mixed at one level)"
_CTRL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")
_COLON = re.compile(r":(?=[ \t]|$)")
_COMMENT = re.compile(r"(?:^|\s)#")
_INT = re.compile(r"[-+]?(?:0|[1-9][0-9]*)")
_FLOAT = re.compile(r"[-+]?(?:[0-9]+\.[0-9]*|\.[0-9]+)(?:[eE][-+][0-9]+)?")
_ESC = {"0": "\0", "a": "\a", "b": "\b", "t": "\t", "n": "\n", "v": "\v", "f": "\f", "r": "\r", "e": "\x1b", " ": " ",
        '"': '"', "/": "/", "\\": "\\", "N": "\x85", "_": "\xa0", "L": " ", "P": " "}


def _err(no, what):
    return ValueError(f"answers.yaml line {no}: {what}; {_TAIL}")


def _resolve(t):
    low = t.lower()
    if low in ("true", "false"):
        return low == "true"
    if low in ("null", "~"):
        return None
    if _INT.fullmatch(t) and len(t) < 4000:  # int() refuses very long digit strings
        return int(t)
    if _FLOAT.fullmatch(t):
        return float(t)
    return t


def _refuse_start(c, no):
    if c == "{":
        raise _err(no, "flow mappings ({...}) are not supported")
    if c in "&*!":
        raise _err(no, "anchors (&), aliases (*) and tags (!) are not supported")
    if c in "|>":
        raise _err(no, "block scalars (| and >) are not supported")
    if c in "%@`,]}":
        raise _err(no, f"a value cannot start with '{c}' (put it in quotes)")


def _quoted(s, i, no):
    """Parse the quoted string that starts at s[i]; return (value, index after the closing quote)."""
    q, j, out = s[i], i + 1, []
    while j < len(s):
        c = s[j]
        if q == "'":
            if c == "'":
                if s[j + 1:j + 2] == "'":
                    out.append("'")
                    j += 2
                    continue
                return "".join(out), j + 1
        elif c == '"':
            return "".join(out), j + 1
        elif c == "\\":
            e = s[j + 1:j + 2]
            if e in _ESC:
                out.append(_ESC[e])
                j += 2
                continue
            n = {"x": 2, "u": 4, "U": 8}.get(e, 0)
            h = s[j + 2:j + 2 + n]
            if not n or len(h) != n or not re.fullmatch(r"[0-9a-fA-F]+", h) or 0xD800 <= int(h, 16) <= 0xDFFF or int(h, 16) > 0x10FFFF:
                raise _err(no, "unknown escape in a double-quoted string")
            out.append(chr(int(h, 16)))
            j += 2 + n
            continue
        out.append(c)
        j += 1
    raise _err(no, "unterminated quoted string")


def _tail(tail, no):
    if tail.strip(" ") == "" or (tail.startswith(" ") and tail.lstrip(" ").startswith("#")):
        return
    raise _err(no, "unexpected text after the closing quote or bracket")


def _bare(text, no):
    m = _COMMENT.search(text)
    text = (text[:m.start()] if m else text).rstrip(" ")
    if "\t" in text:
        raise _err(no, "tabs are not supported")
    if ": " in text or text.endswith(":"):
        raise _err(no, "'key: value' is not allowed here (lists of mappings and multi-line values are not supported)")
    if text == "-" or text.startswith(("- ", "? ")):
        raise _err(no, "a '- ' or '? ' marker is not allowed here")
    return _resolve(text)


def _flow(s, no):
    items, j = [], 1
    while True:
        while s[j:j + 1] == " ":
            j += 1
        c = s[j:j + 1]
        if c == "":
            raise _err(no, "an inline list must close with ']' on the same line")
        if c == "]":
            break
        if c == ",":
            raise _err(no, "empty item in an inline list")
        if c in "\"'":
            v, j = _quoted(s, j, no)
        else:
            if c == "[":
                raise _err(no, "nested inline lists are not supported")
            _refuse_start(c, no)
            k = j
            while k < len(s) and s[k] not in ",]":
                k += 1
            if k >= len(s):
                raise _err(no, "an inline list must close with ']' on the same line")
            text = s[j:k].strip(" ")
            if "[" in text or "{" in text:
                raise _err(no, "nested inline lists and flow mappings are not supported")
            if "\t" in text or _COMMENT.search(text):
                raise _err(no, "tabs and comments are not supported inside an inline list")
            if ": " in text or text.endswith(":"):
                raise _err(no, "'key: value' is not allowed here (lists of mappings are not supported)")
            v, j = _resolve(text), k
        items.append(v)
        while s[j:j + 1] == " ":
            j += 1
        if s[j:j + 1] == ",":
            j += 1
        elif s[j:j + 1] != "]":
            raise _err(no, "expected ',' or ']' in an inline list")
    _tail(s[j + 1:], no)
    return items


def _inline(rest, no):
    c = rest[0]
    if c in "\"'":
        v, j = _quoted(rest, 0, no)
        _tail(rest[j:], no)
        return v
    if c == "[":
        return _flow(rest, no)
    _refuse_start(c, no)
    return _bare(rest, no)


def _split(no, body):
    """The (key, text after the colon) of a 'key: value' line."""
    c = body[0]
    if c in "\"'":
        key, j = _quoted(body, 0, no)
        m = re.match(r" *:(?=[ \t]|$)", body[j:])
        if not m:
            raise _err(no, "a quoted key must be followed by ':'")
        return key, body[j + m.end():]
    if c == "?" and body[1:2] in ("", " "):
        raise _err(no, "'? ' complex keys are not supported")
    if c in "[{":
        raise _err(no, "flow lists and mappings as keys are not supported")
    _refuse_start(c, no)
    m = _COLON.search(body)
    if not m:
        raise _err(no, "this is not a 'key: value' line")
    raw = body[:m.start()].rstrip(" ")
    if not raw:
        raise _err(no, "empty key")
    if "\t" in raw or _COMMENT.search(raw):
        raise _err(no, "tabs and comments are not supported inside a key")
    return _resolve(raw), body[m.end():]


def _is_item(body):
    return body == "-" or body.startswith("- ")


def _lines(text):
    out = []
    for no, raw in enumerate(text.split("\n"), 1):
        if _CTRL.search(raw):
            raise _err(no, "control character")
        body = raw.lstrip(" \t")
        lead = raw[:len(raw) - len(body)]
        if "\t" in lead:
            raise _err(no, "tabs are not allowed for indentation (use spaces)")
        body = body.rstrip(" \t")
        if not body or body.startswith("#"):
            continue
        if body in ("---", "...") or body.startswith(("--- ", "... ")):
            raise _err(no, "multiple documents ('---') are not supported")
        out.append((no, len(lead), body))
    return out


def _map(L, i, ind, depth):
    if depth > MAX_DEPTH:
        raise _err(L[i][0], f"nesting is deeper than {MAX_DEPTH} levels")
    out = {}
    while i < len(L) and L[i][1] == ind:
        no, _, body = L[i]
        if _is_item(body):
            raise _err(no, "a '- ' list item where a 'key: value' line was expected")
        key, rest = _split(no, body)
        if key in out:
            raise _err(no, "duplicate key")
        i += 1
        if rest[:1] == "\t":
            raise _err(no, "tabs are not supported")
        rest = rest.lstrip(" ")
        if rest == "" or rest.startswith("#"):
            nxt = L[i] if i < len(L) else None
            if nxt and nxt[1] > ind:
                out[key], i = _block(L, i, depth + 1)
            elif nxt and nxt[1] == ind and _is_item(nxt[2]):
                out[key], i = _list(L, i, ind, depth + 1)
            else:
                out[key] = None
        else:
            out[key] = _inline(rest, no)
        if i < len(L) and L[i][1] > ind:
            raise _err(L[i][0], _BAD_INDENT)
    return out, i


def _list(L, i, ind, depth):
    if depth > MAX_DEPTH:
        raise _err(L[i][0], f"nesting is deeper than {MAX_DEPTH} levels")
    out = []
    while i < len(L) and L[i][1] == ind and _is_item(L[i][2]):
        no, _, body = L[i]
        i += 1
        rest = body[1:].lstrip(" ")
        if rest == "" or rest.startswith("#"):
            if i < len(L) and L[i][1] > ind:
                raise _err(L[i][0], "a nested block under a bare '-' is not supported")
            out.append(None)
        elif _is_item(rest):
            raise _err(no, "nested '- - ' lists are not supported")
        else:
            out.append(_inline(rest, no))
        if i < len(L) and L[i][1] > ind:
            raise _err(L[i][0], _BAD_INDENT)
    return out, i


def _block(L, i, depth):
    return (_list if _is_item(L[i][2]) else _map)(L, i, L[i][1], depth)


def loads(text):
    """Parse one document. Returns a dict, a list, or None for an empty document."""
    if text.startswith("﻿"):
        text = text[1:]
    if len(text.encode("utf-8", "surrogatepass")) > MAX_BYTES:
        raise _err(1, "the file is larger than 200 KB")
    L = _lines(text.replace("\r\n", "\n").replace("\r", "\n"))
    if not L:
        return None
    node, i = _block(L, 0, 1)
    if i < len(L):
        raise _err(L[i][0], _BAD_INDENT)
    return node


def load(path):
    with open(path, "rb") as fh:
        data = fh.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise _err(1, "the file is larger than 200 KB")
    try:
        return loads(data.decode("utf-8-sig"))
    except UnicodeDecodeError:
        raise _err(1, "the file is not valid UTF-8 (save it as UTF-8)") from None
