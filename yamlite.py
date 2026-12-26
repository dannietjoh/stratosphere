"""A tiny stdlib-only YAML reader for this repo's config files.

The launch configs are simple: mappings, a few nested objects, one flat list
of strings ("args"), and scalars (strings, integers, floats, true/false) with
comments.  This module parses that subset — block style, flow style ("[a, b]",
"{a: b}") and single/double-quoted strings — and because JSON is a subset of
it, it also reads the JSON configs that predate the migration (a JSON file
parses to exactly what json.loads gives).

It is deliberately not a YAML implementation: no anchors or aliases, no
multi-line scalars, no tags, no tabs for indentation.  Errors name the line.
Booleans are true/false only (YAML 1.2 core); yes/no/on/off stay strings, so
values like mtp: "on" are never silently turned into booleans.

Library:  parse(text) -> value        load(path) -> value
CLI:      python yamlite.py --to-json FILE      (YAML or JSON -> JSON on stdout)
"""

import json
import re
import sys
from pathlib import Path


class YamlError(ValueError):
    """A config file this parser cannot read; the message names the line."""


_INT = re.compile(r"^[-+]?[0-9]+$")
_FLOAT = re.compile(r"^[-+]?(?:[0-9]+\.[0-9]*|\.[0-9]+|[0-9]+)(?:[eE][-+]?[0-9]+)?$")
_KEY_COLON = re.compile(r":(?:\s|$)")
_SIMPLE_ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "0": "\0", "a": "\a", "b": "\b",
                   "f": "\f", "v": "\v", "e": "\x1b", "\\": "\\", '"': '"', "/": "/"}
_HEX_WIDTH = {"x": 2, "u": 4, "U": 8}


def load(path):
    """The config at `path`, read as UTF-8 (a leading BOM is tolerated)."""
    return parse(Path(path).read_text(encoding="utf-8-sig"))


def parse(text):
    """Parse a YAML (or JSON) document into its value; configs are mappings."""
    toks = _tokenize(text)
    if not toks:
        return {}
    if toks[0][1] != 0:
        raise YamlError("line %d: the top level must not be indented" % toks[0][0])
    first = toks[0][2]
    if first[:1] in ("{", "["):
        # A flow-rooted document: JSON (one line or pretty-printed) or a flow
        # mapping/sequence.  Lines are joined back into one string, which also
        # covers flow collections written across several lines.
        return _inline_value(" ".join(t[2] for t in toks), toks[0][0])
    if first.startswith("- "):
        value, i = _parse_sequence(toks, 0, 0)
    else:
        value, i = _parse_mapping(toks, 0, 0)
    if i != len(toks):
        raise YamlError("line %d: unexpected content (indentation is inconsistent)" % toks[i][0])
    return value


# ------------------------------------------------------------------------------- tokenizing

def _tokenize(text):
    """(lineno, indent, content) for every meaningful line: comments and blank
    lines dropped, document markers ignored, trailing comments stripped."""
    toks = []
    for lineno, raw in enumerate(text.splitlines(), 1):
        body = raw.lstrip(" \t")
        if "\t" in raw[:len(raw) - len(body)]:
            raise YamlError("line %d: tabs cannot be used for indentation" % lineno)
        line = _strip_comment(raw)
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        content = line.strip()
        if content in ("---", "..."):
            continue
        toks.append((lineno, indent, content))
    return toks


def _strip_comment(line):
    """Drop a trailing comment ("#" at the start of the line or after
    whitespace), respecting single ('' escape) and double (\\ escape) quotes."""
    out = []
    i, n = 0, len(line)
    while i < n:
        c = line[i]
        if c == "'":
            out.append(c)
            i += 1
            while i < n:
                if line[i] == "'" and i + 1 < n and line[i + 1] == "'":
                    out.append("''")
                    i += 2
                elif line[i] == "'":
                    out.append("'")
                    i += 1
                    break
                else:
                    out.append(line[i])
                    i += 1
            else:
                break                       # unterminated: the rest is inside the string
        elif c == '"':
            out.append(c)
            i += 1
            closed = False
            while i < n:
                if line[i] == "\\" and i + 1 < n:
                    out.append(line[i:i + 2])
                    i += 2
                elif line[i] == '"':
                    out.append('"')
                    i += 1
                    closed = True
                    break
                else:
                    out.append(line[i])
                    i += 1
            if not closed:
                break                       # unterminated: the rest is inside the string
        elif c == "#" and (i == 0 or line[i - 1] in " \t"):
            break
        else:
            out.append(c)
            i += 1
    return "".join(out)


# ------------------------------------------------------------------------------- scalars

def _read_quoted(s, pos, lineno):
    """The quoted string starting at s[pos]; returns (value, index after the closing quote)."""
    quote = s[pos]
    i, out, n = pos + 1, [], len(s)
    if quote == "'":
        while i < n:
            if s[i] == "'":
                if i + 1 < n and s[i + 1] == "'":
                    out.append("'")         # '' is an escaped single quote
                    i += 2
                    continue
                return "".join(out), i + 1
            out.append(s[i])
            i += 1
        raise YamlError("line %d: unterminated single-quoted string" % lineno)
    while i < n:
        c = s[i]
        if c == '"':
            return "".join(out), i + 1
        if c != "\\":
            out.append(c)
            i += 1
            continue
        if i + 1 >= n:
            raise YamlError("line %d: the line ends with a dangling backslash" % lineno)
        e = s[i + 1]
        if e in _SIMPLE_ESCAPES:
            out.append(_SIMPLE_ESCAPES[e])
            i += 2
        elif e in _HEX_WIDTH:
            width = _HEX_WIDTH[e]
            digits = s[i + 2:i + 2 + width]
            if len(digits) < width or not all(d in "0123456789abcdefABCDEF" for d in digits):
                raise YamlError("line %d: malformed \\%s escape" % (lineno, e))
            out.append(chr(int(digits, 16)))
            i += 2 + width
        else:
            raise YamlError("line %d: unknown escape \\%s" % (lineno, e))
    raise YamlError("line %d: unterminated double-quoted string" % lineno)


def _plain(text):
    """A plain (unquoted) scalar: null, true/false, int, float, else string."""
    if text in ("", "~", "null", "Null", "NULL"):
        return None
    low = text.lower()
    if low == "true":
        return True
    if low == "false":
        return False
    if _INT.match(text):
        return int(text)
    if _FLOAT.match(text):
        return float(text)
    return text


def _inline_value(rest, lineno):
    """The value written on the same line as its key (or a sequence entry)."""
    if rest[0] in "[{":
        value, end = _flow_value(rest, 0, lineno)
        if rest[end:].strip():
            raise YamlError("line %d: unexpected text after the flow collection: %r"
                            % (lineno, rest[end:].strip()))
        return value
    if rest[0] in "'\"":
        value, end = _read_quoted(rest, 0, lineno)
        if rest[end:].strip():
            raise YamlError("line %d: unexpected text after the quoted value" % lineno)
        return value
    return _plain(rest)


# ------------------------------------------------------------------------------- flow collections

def _skip_ws(s, i):
    while i < len(s) and s[i] in " \t":
        i += 1
    return i


def _flow_value(s, i, lineno):
    """A value inside a flow collection: nested flow, quoted or plain scalar."""
    i = _skip_ws(s, i)
    if i >= len(s):
        raise YamlError("line %d: unexpected end of the flow collection" % lineno)
    if s[i] in "[{":
        return _flow_collection(s, i, lineno)
    if s[i] in "'\"":
        return _read_quoted(s, i, lineno)
    start = i
    while i < len(s) and s[i] not in ",]}":
        i += 1
    text = s[start:i].strip()
    if not text:
        raise YamlError("line %d: empty value in the flow collection" % lineno)
    return _plain(text), i


def _flow_collection(s, i, lineno):
    if s[i] == "{":
        return _flow_mapping(s, i + 1, lineno)
    return _flow_sequence(s, i + 1, lineno)


def _flow_mapping(s, i, lineno):
    result = {}
    while True:
        i = _skip_ws(s, i)
        if i >= len(s):
            raise YamlError("line %d: unterminated flow mapping" % lineno)
        if s[i] == "}":
            return result, i + 1
        if s[i] in "'\"":
            key, i = _read_quoted(s, i, lineno)
        else:
            start = i
            while i < len(s) and s[i] not in ":,}":
                i += 1
            key = s[start:i].strip()
            if not key:
                raise YamlError("line %d: empty key in the flow mapping" % lineno)
        i = _skip_ws(s, i)
        if i >= len(s) or s[i] != ":":
            raise YamlError("line %d: expected ':' after the key in the flow mapping" % lineno)
        value, i = _flow_value(s, i + 1, lineno)
        result[str(key)] = value
        i = _skip_ws(s, i)
        if i < len(s) and s[i] == ",":
            i += 1
            continue
        if i < len(s) and s[i] == "}":
            return result, i + 1
        raise YamlError("line %d: expected ',' or '}' in the flow mapping" % lineno)


def _flow_sequence(s, i, lineno):
    result = []
    while True:
        i = _skip_ws(s, i)
        if i >= len(s):
            raise YamlError("line %d: unterminated flow sequence" % lineno)
        if s[i] == "]":
            return result, i + 1
        value, i = _flow_value(s, i, lineno)
        result.append(value)
        i = _skip_ws(s, i)
        if i < len(s) and s[i] == ",":
            i += 1
            continue
        if i < len(s) and s[i] == "]":
            return result, i + 1
        raise YamlError("line %d: expected ',' or ']' in the flow sequence" % lineno)


# ------------------------------------------------------------------------------- block collections

def _split_key(content, lineno):
    """(key, rest) of a "key: value" line; keys may be quoted (JSON style)."""
    if content[0] in "'\"":
        key, end = _read_quoted(content, 0, lineno)
        after = content[end:].lstrip(" \t")
        if not after.startswith(":"):
            raise YamlError("line %d: expected ':' after the key" % lineno)
        return str(key), after[1:].strip()
    m = _KEY_COLON.search(content)
    if not m:
        raise YamlError("line %d: expected 'key: value' (no ':' found)" % lineno)
    return content[:m.start()].strip(), content[m.end():].strip()


def _parse_mapping(toks, i, indent):
    result = {}
    while i < len(toks):
        lineno, ind, content = toks[i]
        if ind < indent:
            break
        if ind > indent:
            raise YamlError("line %d: unexpected indentation (expected %d spaces)" % (lineno, indent))
        if content.startswith("- "):
            raise YamlError("line %d: a sequence entry (- ...) cannot appear inside a mapping" % lineno)
        key, rest = _split_key(content, lineno)
        i += 1
        if rest:
            value = _inline_value(rest, lineno)
        else:
            value, i = _parse_block_value(toks, i, indent)
        result[key] = value
    return result, i


def _parse_sequence(toks, i, indent):
    result = []
    while i < len(toks):
        lineno, ind, content = toks[i]
        if ind < indent:
            break
        if ind > indent:
            raise YamlError("line %d: unexpected indentation (expected %d spaces)" % (lineno, indent))
        if not content.startswith("- "):
            raise YamlError("line %d: expected a sequence entry (- ...)" % lineno)
        i += 1
        rest = content[2:].strip()
        if rest:
            result.append(_inline_value(rest, lineno))
        else:
            value, i = _parse_block_value(toks, i, indent)
            result.append(value)
    return result, i


def _parse_block_value(toks, i, indent):
    """The value of a key whose line ended after the colon: lines indented
    deeper than the key are the value (mapping or sequence); nothing deeper
    is null."""
    if i >= len(toks) or toks[i][1] <= indent:
        return None, i
    child_indent = toks[i][1]
    if toks[i][2].startswith("- "):
        return _parse_sequence(toks, i, child_indent)
    return _parse_mapping(toks, i, child_indent)


# ------------------------------------------------------------------------------- CLI

def main(argv=None):
    """--to-json FILE: parse the YAML (or JSON) config and print it as JSON."""
    args = list(sys.argv[1:] if argv is None else argv)
    if len(args) != 2 or args[0] != "--to-json":
        print("usage: python yamlite.py --to-json FILE", file=sys.stderr)
        return 2
    path = args[1]
    try:
        cfg = load(path)
    except (YamlError, OSError) as e:
        print(str(e), file=sys.stderr)
        return 1
    print(json.dumps(cfg, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())