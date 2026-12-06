# SPDX-License-Identifier: Apache-2.0
"""Original reader for the CappedDKP SavedVariables file (WTF\\Account\\<account>\\SavedVariables\\CappedDKP.lua).

It parses only the Lua data WoW writes there (global assignments of tables, strings, numbers and booleans)
and never executes the file. rebuild_export() turns CappedDKP_DB into the same document /cdkp export|json
prints. outbox_rows() returns the character rows the addon copied into CappedDKP_Export at logout, after
checking that they belong to that exact journal.

  export  write journal.json and characters.json from a SavedVariables file (no network, no Git)

WoW writes SavedVariables only at logout or /reload, so the file never shows changes made since then.
"""

import argparse
import hashlib
import json
import math
import re
import sys
from dataclasses import dataclass
from pathlib import Path

_TOOLS = str(Path(__file__).resolve().parent)
if _TOOLS not in sys.path:
    sys.path.insert(0, _TOOLS)

import capped_dkp_ledger as store  # noqa: E402
import capped_dkp_snapshot as snapshot  # noqa: E402
from capped_dkp_ledger import IntegrityError, ToolError  # noqa: E402

MAX_BYTES = snapshot.MAX_SAVED_BYTES
MAX_DEPTH = 64
DATABASE, GUILDS, OUTBOX = "CappedDKP_DB", "CappedDKP_Guilds", "CappedDKP_Export"
OUTBOX_FORMAT, OUTBOX_VERSION = "CappedDKP-outbox", 1
GUILD_KEY = snapshot.GUILD_KEY
# Mirrors emptyArrayFields in CappedDKP/Ledger.lua: an empty table under these keys exports as [].
EMPTY_ARRAY_FIELDS = frozenset({"events", "officers", "lootmasters", "raidleaders", "names", "present", "bosses",
                                "items"})
# Compact event strings use CappedDKP/Wire.lua's local decode limits, not its network packet limits.
COMPACT_BYTES, COMPACT_DEPTH, COMPACT_NODES = 64 * 1024, 20, 20000
KEYWORDS = frozenset({
    "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in", "local", "nil", "not",
    "or", "repeat", "return", "then", "true", "until", "while"})
LARGEST_EXACT = 2 ** 53

_BLANK = re.compile(rb"(?:[ \t\r\n\f\v]+|--(?!\[=*\[)[^\r\n]*)*")
_LONG_OPEN = re.compile(rb"\[(=*)\[")
_NAME = re.compile(rb"[A-Za-z_][A-Za-z0-9_]*")
_NUMBER = re.compile(rb"0[xX][0-9A-Fa-f]+|(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?")
_NUMBER_TAIL = re.compile(rb"[0-9A-Za-z_.]")
_PLAIN = {ord('"'): re.compile(rb'[^"\\\r\n]*'), ord("'"): re.compile(rb"[^'\\\r\n]*")}
_NEWLINES = re.compile(rb"\r\n|\n\r|\r|\n")
_DIGITS = re.compile(rb"[0-9]{1,3}")
_ESCAPES = {ord("a"): 7, ord("b"): 8, ord("f"): 12, ord("n"): 10, ord("r"): 13, ord("t"): 9, ord("v"): 11,
            ord("\\"): 92, ord('"'): 34, ord("'"): 39}


class BooleanKey:
    """A Lua table key of true or false; kept apart from the numbers 1 and 0 that Python would merge it with."""
    __slots__ = ("value",)

    def __init__(self, value):
        self.value = value

    def __eq__(self, other):
        return isinstance(other, BooleanKey) and other.value is self.value

    def __hash__(self):
        return hash(("lua-boolean", self.value))

    def __repr__(self):
        return f"BooleanKey({self.value})"


class _Parser:
    def __init__(self, data: bytes):
        self.data, self.pos = data, 0

    def fail(self, message):
        line = self.data.count(b"\n", 0, self.pos) + 1
        raise IntegrityError(f"SavedVariables line {line}: {message}. The file was not changed")

    def peek(self):
        return self.data[self.pos] if self.pos < len(self.data) else None

    def skip(self):
        while True:
            self.pos = _BLANK.match(self.data, self.pos).end()
            if not self.data.startswith(b"--", self.pos):
                return
            opening = _LONG_OPEN.match(self.data, self.pos + 2)
            self.pos = self.long_body(opening, "comment")[1]

    def long_body(self, opening, label):
        close = b"]" + opening.group(1) + b"]"
        end = self.data.find(close, opening.end())
        if end < 0:
            self.fail(f"unfinished long {label}")
        return self.data[opening.end():end], end + len(close)

    def expect(self, symbol: bytes):
        self.skip()
        if not self.data.startswith(symbol, self.pos):
            self.fail(f"expected '{symbol.decode()}'")
        self.pos += len(symbol)

    def name(self):
        match = _NAME.match(self.data, self.pos)
        return match.group().decode("ascii") if match else None

    def long_string(self, opening):
        body, self.pos = self.long_body(opening, "string")
        if body[:2] in (b"\r\n", b"\n\r"):
            body = body[2:]
        elif body[:1] in (b"\r", b"\n"):
            body = body[1:]
        return _NEWLINES.sub(b"\n", body).decode("utf-8", "surrogateescape")

    def short_string(self, quote):
        data, pos, out = self.data, self.pos + 1, bytearray()
        plain = _PLAIN[quote]
        while True:
            match = plain.match(data, pos)
            out += match.group()
            pos = match.end()
            if pos >= len(data) or data[pos] in (10, 13):
                self.pos = pos
                self.fail("unfinished string")
            if data[pos] == quote:
                self.pos = pos + 1
                return bytes(out).decode("utf-8", "surrogateescape")
            pos += 1
            if pos >= len(data):
                self.pos = pos
                self.fail("unfinished string")
            code = data[pos]
            if code in _ESCAPES:
                out.append(_ESCAPES[code])
                pos += 1
            elif code in (10, 13):
                out.append(10)
                pos += 1
                if pos < len(data) and data[pos] in (10, 13) and data[pos] != code:
                    pos += 1
            elif 48 <= code <= 57:
                digits = _DIGITS.match(data, pos)
                value = int(digits.group())
                if value > 255:
                    self.pos = pos
                    self.fail("escape sequence too large")
                out.append(value)
                pos = digits.end()
            else:
                out.append(code)  # Lua 5.1 keeps an unknown escaped character as itself.
                pos += 1

    def number(self, negative):
        match = _NUMBER.match(self.data, self.pos)
        if not match or _NUMBER_TAIL.match(self.data, match.end()):
            self.fail("malformed number")
        self.pos = match.end()
        text = match.group().decode("ascii")
        value = float(int(text, 16)) if text[:2] in ("0x", "0X") else float(text)
        if negative:
            value = -value
        if not math.isfinite(value):
            self.fail("number is not finite")
        return int(value) if value.is_integer() and abs(value) < LARGEST_EXACT else value

    def value(self, depth):
        self.skip()
        code = self.peek()
        if code is None:
            self.fail("unexpected end of file")
        if code == ord("{"):
            if depth >= MAX_DEPTH:
                self.fail(f"tables nested deeper than {MAX_DEPTH}")
            return self.table(depth + 1)
        if code in _PLAIN:
            return self.short_string(code)
        if code == ord("["):
            opening = _LONG_OPEN.match(self.data, self.pos)
            if opening:
                return self.long_string(opening)
            self.fail("unexpected '['")
        if code == ord("-"):
            self.pos += 1
            self.skip()
            return self.number(True)
        if 48 <= code <= 57 or code == ord("."):
            return self.number(False)
        word = self.name()
        if word in ("nil", "true", "false"):
            self.pos += len(word)
            return None if word == "nil" else word == "true"
        self.fail("unsupported value (only data is read; code is never run)")

    def key(self, value):
        if value is None:
            self.fail("table index is nil")
        if isinstance(value, dict):
            self.fail("table keys that are tables are not supported")
        if isinstance(value, bool):
            return BooleanKey(value)
        if isinstance(value, float) and value.is_integer():
            return int(value)
        return value

    def table(self, depth):
        self.pos += 1
        result, seen, position = {}, set(), 0
        while True:
            self.skip()
            code = self.peek()
            if code == ord("}"):
                self.pos += 1
                return result
            if code == ord("[") and not _LONG_OPEN.match(self.data, self.pos):
                self.pos += 1
                key = self.key(self.value(depth))
                self.expect(b"]")
                self.expect(b"=")
            else:
                word = self.name()
                if word and word not in KEYWORDS:
                    self.pos += len(word)
                    self.expect(b"=")
                    key = word
                else:
                    position += 1
                    key = position
            item = self.value(depth)
            if key in seen:
                self.fail(f"duplicate table key {key!r}")
            seen.add(key)
            if item is not None:
                result[key] = item
            self.skip()
            code = self.peek()
            if code in (ord(","), ord(";")):
                self.pos += 1
            elif code != ord("}"):
                self.fail("expected ',' or '}' in table")

    def chunk(self):
        result, seen = {}, set()
        while True:
            self.skip()
            if self.pos >= len(self.data):
                return result
            word = self.name()
            if not word or word in KEYWORDS:
                self.fail("expected a global assignment such as CappedDKP_DB = {...}")
            self.pos += len(word)
            self.expect(b"=")
            item = self.value(0)
            if word in seen:
                self.fail(f"{word} is assigned twice")
            seen.add(word)
            if item is not None:
                result[word] = item
            self.skip()
            if self.peek() == ord(";"):
                self.pos += 1


def parse(content: bytes) -> dict:
    """Return the globals a SavedVariables file assigns. Strings keep their raw bytes (surrogateescape)."""
    if content.startswith(b"\xef\xbb\xbf"):
        content = content[3:]
    return _Parser(content).chunk()


def utf8(text: str) -> str:
    try:
        return text.encode("utf-8", "surrogateescape").decode("utf-8")
    except UnicodeError:
        raise IntegrityError("A saved string is not valid UTF-8 text") from None


def lua_number_json(value):
    """What json.loads returns for the addon's tostring() of a number (Lua 5.1 prints %.14g)."""
    number = float(value)
    if not math.isfinite(number):
        raise IntegrityError("A saved number is not finite")
    text = "%.14g" % number
    return int(text) if re.fullmatch(r"-?[0-9]+", text) else float(text)


def to_json(value, hint=None):
    """Mirror jsonEncode in CappedDKP/Ledger.lua followed by json.loads."""
    if value is None or isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return lua_number_json(value)
    if isinstance(value, str):
        return utf8(value)
    if not value:
        return [] if hint in EMPTY_ARRAY_FIELDS else {}
    keys = list(value)
    if all(type(key) is int and key >= 1 for key in keys) and max(keys) == len(keys):
        return [to_json(value[index]) for index in range(1, len(keys) + 1)]
    result = {}
    for key in keys:
        if not isinstance(key, str):
            raise IntegrityError("A saved table mixes list and named entries; the addon cannot export it either")
        result[utf8(key)] = to_json(value[key], key)
    return result


def compact_event(text: str, identity: int) -> dict:
    """Decode a packed event without evaluating Lua or changing its canonical contents."""
    try:
        if not text.isascii() or not 0 < len(text) <= COMPACT_BYTES:
            raise ValueError("compact event size or encoding is invalid")
        event = json.loads(text, object_pairs_hook=snapshot.unique_object,
                           parse_constant=snapshot.invalid_number, parse_float=snapshot.finite_float)
        nodes = 0

        def check(value, depth=1):
            nonlocal nodes
            nodes += 1
            if isinstance(value, (dict, list)):
                if depth > COMPACT_DEPTH:
                    raise ValueError("compact event is nested too deeply")
                if isinstance(value, dict):
                    for key in value:
                        check(key, depth + 1)
                    values = value.values()
                else:
                    values = value
                for child in values:
                    check(child, depth + 1)
            elif isinstance(value, str):
                if "\0" in value:
                    raise ValueError("compact event contains NUL")
                value.encode("utf-8")
            elif isinstance(value, bool):
                pass
            elif type(value) in (int, float):
                if not -1e14 < value < 1e14 or (type(value) is float and lua_number_json(value) != value):
                    raise ValueError("compact event number is not portable")
            else:
                raise ValueError("compact event contains null")
            if nodes > COMPACT_NODES:
                raise ValueError("compact event has too many values")

        check(event)
        if not isinstance(event, dict):
            raise ValueError("compact event is not an object")
        return event
    except (ValueError, RecursionError, UnicodeError) as error:
        raise IntegrityError(f"Cannot decode saved event {identity}: {error}. The file was not changed") from None


def rebuild_export(saved: dict) -> dict:
    database = saved.get(DATABASE)
    if not isinstance(database, dict):
        raise IntegrityError(f"{DATABASE} is missing: log in once with CappedDKP enabled, then log out")
    if type(database.get("version")) is not int or database["version"] not in (
            snapshot.DB_VERSION, snapshot.PACKED_VERSION):
        raise IntegrityError("Unsupported saved journal version; update the addon and start a new guild ledger")
    if database["version"] == snapshot.PACKED_VERSION:
        events = database.get("events")
        if not isinstance(events, dict) or set(events) != set(range(1, len(events) + 1)):
            raise IntegrityError("The compact saved journal has invalid or missing event indices")
        result = to_json({key: value for key, value in database.items() if key != "events"}, "database")
        result["version"] = snapshot.DB_VERSION
        result["events"] = [compact_event(events[index], index) if isinstance(events[index], str)
                            else to_json(events[index]) for index in range(1, len(events) + 1)]
    else:
        result = to_json(database, "database")
    document = {"database": result, "exportVersion": snapshot.EXPORT_VERSION, "format": "CappedDKP"}
    try:
        snapshot.check_export(document)
    except ValueError as error:
        raise IntegrityError(f"The saved journal is not a valid export: {error}") from None
    return document


def outbox_rows(saved: dict, document: dict) -> list:
    outbox = saved.get(OUTBOX)
    if not isinstance(outbox, dict) or outbox.get("format") != OUTBOX_FORMAT:
        raise IntegrityError("No upload outbox in SavedVariables: update the addon, then log out or /reload")
    if type(outbox.get("version")) is not int or outbox["version"] != OUTBOX_VERSION:
        raise IntegrityError("The upload outbox has an unsupported version; update the companion tools")
    if outbox.get("unavailable") is not None:
        reason = store.clip(utf8(str(outbox["unavailable"])), 200)
        raise IntegrityError(f"The addon wrote no character rows at logout: {reason}")
    registry = saved.get(GUILDS)
    active = registry.get("active") if isinstance(registry, dict) else None
    if not isinstance(active, str) or not GUILD_KEY.fullmatch(active):
        raise IntegrityError("The guild identity is missing or invalid; log out with an updated PwB Loot addon "
                             "before uploading")
    if outbox.get("guild") != active:
        raise IntegrityError("The upload outbox guild does not match the active guild; log out once more with "
                             "PwB Loot before uploading")
    events = document["database"]["events"]
    if events and events[0]["data"]["guildKey"] != active:
        raise IntegrityError("The journal setup does not match the active guild; nothing can be uploaded")
    last = events[-1] if events else {"time": 0, "kind": ""}
    count, when, kind = outbox.get("events"), outbox.get("lastEventTime"), outbox.get("lastEventKind")
    if (type(count) is not int or count != len(events) or isinstance(when, bool)
            or not isinstance(when, (int, float)) or lua_number_json(when) != last["time"]
            or not isinstance(kind, str) or utf8(kind) != last["kind"]):
        raise IntegrityError("The upload outbox does not match the saved journal; log in, then log out or "
                             "/reload once more so the addon rewrites both")
    text = outbox.get("characters")
    if not isinstance(text, str):
        raise IntegrityError("The upload outbox has no character rows")
    try:
        rows = json.loads(utf8(text), object_pairs_hook=snapshot.unique_object,
                          parse_constant=snapshot.invalid_number, parse_float=snapshot.finite_float)
    except (ValueError, RecursionError) as error:
        raise IntegrityError(f"The outbox character rows are not valid JSON: {error}") from None
    return store.validate_rows(rows)


@dataclass(frozen=True)
class Saved:
    document: dict
    rows: list
    events: int
    chain_head: str
    saved_at: object
    sha256: str
    size: int
    guild_key: str


def read_bytes(path) -> bytes:
    try:
        return snapshot.bounded_read(Path(path), MAX_BYTES)
    except (OSError, ValueError) as error:
        raise ToolError(f"Cannot read the SavedVariables file: {error}") from None


def read_saved(path) -> Saved:
    content = read_bytes(path)
    saved = parse(content)
    document = rebuild_export(saved)
    registry = saved.get(GUILDS)
    guild_key = registry.get("active") if isinstance(registry, dict) else None
    if not isinstance(guild_key, str) or not GUILD_KEY.fullmatch(guild_key):
        raise IntegrityError("The guild identity is missing or invalid; log out with an updated PwB Loot addon "
                             "before uploading")
    rows = outbox_rows(saved, document)
    events = document["database"]["events"]
    store.check_identity(events, rows)
    saved_at = saved[OUTBOX].get("savedAt")
    return Saved(document, rows, len(events), store.chain_heads(events)[-1],
                 saved_at if type(saved_at) is int else None, hashlib.sha256(content).hexdigest(), len(content),
                 guild_key)


def export_files(saved: Saved, export_path, characters_path, durable: bool = True) -> None:
    store.write_atomic(Path(export_path), (store.canonical(saved.document) + "\n").encode("ascii"), durable)
    store.write_atomic(Path(characters_path), store.indented(saved.rows), durable)


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise ToolError(message)


def main(argv=None) -> int:
    parser = Parser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    export = commands.add_parser("export", help="write journal.json and characters.json from SavedVariables")
    export.add_argument("--saved-variables", required=True, metavar="FILE", help="...\\SavedVariables\\CappedDKP.lua")
    export.add_argument("--export", required=True, metavar="FILE", help="journal output (same as /cdkp export|json)")
    export.add_argument("--characters", required=True, metavar="FILE",
                        help="character rows output (same as /cdkp characters|json)")
    try:
        args = parser.parse_args(argv)
        source = Path(args.saved_variables).resolve()
        if source in (Path(args.export).resolve(), Path(args.characters).resolve()):
            raise ToolError("Write the outputs somewhere else; the SavedVariables file is never changed")
        saved = read_saved(source)
        export_files(saved, args.export, args.characters)
    except ToolError as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return error.code
    except OSError as error:
        print(f"ERROR: File operation failed: {type(error).__name__}: {error.strerror or error}", file=sys.stderr)
        return 1
    print(f"Wrote {saved.events} events and {len(saved.rows)} character rows (chain head {saved.chain_head}).")
    print("These are the files /cdkp export|json and /cdkp characters|json print; review before ingesting.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
