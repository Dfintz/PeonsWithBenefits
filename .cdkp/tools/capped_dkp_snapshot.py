# SPDX-License-Identifier: Apache-2.0
"""Original offline snapshot identity tool; never executes or imports SavedVariables.

This records file identities, not ledger correctness, officer approval or GitHub freshness.
"""

import argparse
import hashlib
import json
import math
import re
import sys
from pathlib import Path

MAX_EXPORT_BYTES = 16 * 1024 * 1024
MAX_SAVED_BYTES = 64 * 1024 * 1024
DB_VERSION, PACKED_VERSION, EVENT_VERSION, EXPORT_VERSION = 3, 4, 2, 2
GUILD_POLICY = "guild-setup-v2"
GUILD_KEY = re.compile(r"club:[1-9][0-9]{0,19}\Z")
RETIRED_RULES = frozenset(("adopt", "policy", "cap", "ruleset", "lootmethod", "lootrules", "flex", "rotlist", "bids"))
POINTS_ONLY = frozenset(("adjust", "creditrepair", "decay", "settlecredit", "raidpenalty", "assignment",
                         "specialaward", "plan", "lateplan", "progression", "lootmode"))
GUILD_OPTION_LIMITS = {
    "boss": (0, 1000), "finalBoss": (0, 1000), "fullClear": (0, 1000),
    "allowance": (1, 1000), "fullCap": (1, 100000), "trialCap": (1, 100000),
    "decay": (1, 50), "minimum": (1, 1000), "window": (10, 120),
    "weaponNeed": (1, 10000), "weaponGreed": (0, 10000), "trinketNeed": (1, 10000),
    "trinketGreed": (0, 10000), "otherNeed": (1, 10000), "otherGreed": (0, 10000),
    "latePenalty": (1, 1000), "noShowPenalty": (1, 1000), "consumablesPenalty": (1, 1000),
    "resistanceCost": (0, 10000),
}
FINANCIAL_TOGGLES = frozenset(("allowanceEnabled", "capEnabled", "decayEnabled", "penaltiesEnabled",
                               "consumablesEnabled", "specialEnabled"))
GUILD_OPTION_TOGGLES = FINANCIAL_TOGGLES | {"mainSpecFirst"}


def check_rules(method, track, options):
    if (method not in ("council", "capped", "bids") or type(track) is not bool
            or not track and method != "council"):
        raise ValueError("Invalid guild method or DKP tracking; update the addon")
    if not isinstance(options, dict) or options.keys() != GUILD_OPTION_LIMITS.keys() | GUILD_OPTION_TOGGLES:
        raise ValueError("Invalid or unsupported guild options; update the addon")
    for key, (low, high) in GUILD_OPTION_LIMITS.items():
        if type(options[key]) is not int or not low <= options[key] <= high:
            raise ValueError(f"Invalid guild option: {key}")
    if any(type(options[key]) is not bool for key in GUILD_OPTION_TOGGLES):
        raise ValueError("Invalid guild toggle")
    if method == "capped" and not options["mainSpecFirst"]:
        raise ValueError("DKP Cap must retain its Need/Greed eligibility")
    if not track and any(options[key] for key in FINANCIAL_TOGGLES | {"boss", "finalBoss", "fullClear"}):
        raise ValueError("Financial rules must be off when DKP is not used")


def bounded_read(path: Path, limit: int) -> bytes:
    with path.open("rb") as stream:
        content = stream.read(limit + 1)
    if len(content) > limit:
        raise ValueError(f"{path.name} exceeds the {limit}-byte read limit")
    if not content:
        raise ValueError(f"{path.name} is empty")
    return content


def unique_object(pairs: list) -> dict:
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON key: {key}")
        result[key] = value
    return result


def invalid_number(value: str) -> None:
    raise ValueError(f"Non-finite JSON number: {value}")


def finite_float(value: str) -> float:
    result = float(value)
    if not math.isfinite(result):
        raise ValueError("Non-finite JSON number")
    return result


def decode_json(content: bytes) -> dict:
    result = json.loads(
        content.decode("utf-8-sig"),
        object_pairs_hook=unique_object,
        parse_constant=invalid_number,
        parse_float=finite_float,
    )
    if not isinstance(result, dict):
        raise ValueError("JSON root must be an object")
    return result


def read_export(path: Path) -> tuple[bytes, dict]:
    # Text editors may append a newline/BOM. Interior bytes are never reformatted.
    content = bounded_read(path, MAX_EXPORT_BYTES)
    if content.startswith(b"\xef\xbb\xbf"):
        content = content[3:]
    content = content.strip(b" \t\r\n")
    document = decode_json(content)
    check_export(document)
    return content, document


def check_export(document: dict) -> None:
    if document.get("format") != "CappedDKP" or type(document.get("exportVersion")) is not int \
            or document["exportVersion"] != EXPORT_VERSION:
        raise ValueError("Unsupported journal export; update the addon and use its complete /cdkp export|json")
    if "testMode" in document or "scenario" in document:
        raise ValueError("Practice exports cannot identify an official snapshot")
    database = document.get("database")
    if not isinstance(database, dict) or type(database.get("version")) is not int \
            or database["version"] != DB_VERSION or not isinstance(database.get("events"), list):
        raise ValueError("Unsupported journal database; update the addon and start a new guild ledger")
    track, method = None, None
    for index, event in enumerate(database["events"], 1):
        if not isinstance(event, dict) or type(event.get("id")) is not int or event["id"] != index:
            raise ValueError(f"Gap, duplicate or invalid event identity at row {index}")
        if type(event.get("version")) is not int or event["version"] != EVENT_VERSION:
            raise ValueError(f"Unsupported journal entry at row {index}; update the addon")
        if type(event.get("time")) is not int or event["time"] < 0 \
                or not isinstance(event.get("data"), dict) \
                or not isinstance(event.get("kind"), str) or not event["kind"] \
                or not isinstance(event.get("actor"), str) or not event["actor"]:
            raise ValueError(f"Invalid event envelope at row {index}")
        kind, data = event["kind"], event["data"]
        if (index == 1) != (kind == "setup") or kind in RETIRED_RULES:
            raise ValueError("Expected a current guild setup followed by current records; update the addon")
        if kind == "setup":
            method, track = data.get("method"), data.get("trackDKP")
            ranks = data.get("rankMappings")
            if (not isinstance(data.get("guildKey"), str) or not GUILD_KEY.fullmatch(data["guildKey"])
                    or data.get("membershipPolicy") != "membership-v1" or data.get("leader") != event["actor"]
                    or not isinstance(ranks, dict) or len(ranks) > 128
                    or any(not name or len(name.encode("utf-8")) > 160 or status not in ("full", "trial")
                           for name, status in ranks.items())
                    or any(not isinstance(data.get(role), list) or not data[role]
                           or not all(isinstance(name, str) and name for name in data[role])
                           or len(set(data[role])) != len(data[role])
                           for role in ("officers", "lootmasters", "raidleaders"))):
                raise ValueError("Invalid guild setup, roles or rank mappings; update the addon")
        elif "trackDKP" in data and data["trackDKP"] is not track:
            raise ValueError("DKP tracking cannot change within a guild ledger")
        if kind == "lootmode":
            method = data.get("method")
        if kind in ("setup", "lootsetting", "lootmode"):
            if data.get("rulesPolicy") != GUILD_POLICY:
                raise ValueError("Unsupported guild rules; update the addon")
            check_rules(method, track, data.get("options"))
        if not track and (kind in POINTS_ONLY or kind == "lootsetting" and data.get("key") != "mainSpecFirst"
                          or kind == "councilaward" and any(
                              type(source["cost"]) is not int or source["cost"] != 0
                              for source in (data, event.get("result")) if isinstance(source, dict) and "cost" in source)):
            raise ValueError("DKP is not used by this Council")


def export_identity(path: Path) -> tuple[int, str]:
    content, document = read_export(path)
    return len(document["database"]["events"]), hashlib.sha256(content).hexdigest()


def compare_exports(approved_path: Path, local_path: Path) -> dict:
    approved_bytes, approved = read_export(approved_path)
    local_bytes, local = read_export(local_path)
    approved_events = approved["database"]["events"]
    local_events = local["database"]["events"]
    # Compare every stored field, including historic results, not just event IDs.
    def exact(value):
        return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True)

    first_conflict = next(
        (index for index, (left, right) in enumerate(zip(approved_events, local_events), 1)
         if exact(left) != exact(right)), None
    )
    approved["database"]["events"] = []
    local["database"]["events"] = []
    if exact(approved) != exact(local):
        status = "metadata-conflict"
    elif first_conflict is not None:
        status = "conflicting-history"
    elif len(local_events) > len(approved_events):
        status = "local-unsubmitted-events"
    elif len(local_events) < len(approved_events):
        status = "approved-extension"
    elif approved_bytes == local_bytes:
        status = "identical"
    else:
        status = "encoding-differs"
    return {
        "status": status, "firstConflictingEvent": first_conflict,
        "approvedEvents": len(approved_events), "localEvents": len(local_events),
        "approvedJournalSha256": hashlib.sha256(approved_bytes).hexdigest(),
        "localJournalSha256": hashlib.sha256(local_bytes).hexdigest(),
        "scope": "read-only structural comparison; no replay, approval, freshness, file pairing or copy authorization",
    }


def revision(value: str) -> str:
    if not isinstance(value, str) or not re.fullmatch(r"[a-fA-F0-9]{40}", value):
        raise ValueError("Revision must be the full 40-hex commit checked manually on GitHub")
    return value.lower()


def identity(export_path: Path, saved_path: Path, commit: str) -> dict:
    count, journal_hash = export_identity(export_path)
    saved_hash = hashlib.sha256(bounded_read(saved_path, MAX_SAVED_BYTES)).hexdigest()
    return {
        "format": "CappedDKP-snapshot-identity",
        "version": 1,
        "reviewedRevision": revision(commit),
        "lastEventId": count,
        "journalSha256": journal_hash,
        "savedVariablesSha256": saved_hash,
        "scope": "identity-only; no replay, approval, freshness or SavedVariables/journal pairing validation",
    }


def verify(manifest: dict, actual: dict) -> None:
    for key, value in actual.items():
        if type(manifest.get(key)) is not type(value) or manifest[key] != value:
            raise ValueError(f"Snapshot identity mismatch: {key}; preserve both snapshots and reconcile")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("create", "verify"):
        sub = commands.add_parser(name)
        sub.add_argument("--export-json", type=Path, required=True)
        sub.add_argument("--saved-variables", type=Path, required=True)
        sub.add_argument("--revision", required=True, help="Manually checked approved GitHub commit; not queried")
        sub.add_argument("--manifest", type=Path, required=True)
    compare = commands.add_parser("compare", help="Compare approved and local JSON history without replacing anything")
    compare.add_argument("--approved-json", type=Path, required=True)
    compare.add_argument("--local-json", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "compare":
            result = compare_exports(args.approved_json, args.local_json)
            print(json.dumps(result, indent=2))
            print("PRESERVE BOTH snapshots. Never overwrite local-only events; reconcile with officers.")
            print("An approved extension still needs independent review, backup and successful addon replay.")
            return 0 if result["status"] == "identical" else 2
        actual = identity(args.export_json, args.saved_variables, args.revision)
        if args.command == "create":
            # Exclusive create also protects an accidentally selected input file.
            with args.manifest.open("x", encoding="utf-8", newline="\n") as stream:
                stream.write(json.dumps(actual, indent=2) + "\n")
        else:
            verify(decode_json(bounded_read(args.manifest, MAX_EXPORT_BYTES)), actual)
        print("IDENTITY ONLY: no approval, replay, freshness or file/journal pairing verification.")
        print(f"Last event ID: {actual['lastEventId']}")
        print(f"SavedVariables SHA-256: {actual['savedVariablesSha256']}")
        print("Compare in game (does not import files or authenticate approval):")
        print(f"/cdkp snapshotcheck|{actual['reviewedRevision']}|"
              f"{actual['lastEventId']}|{actual['journalSha256']}")
        return 0
    except (OSError, ValueError, RecursionError) as error:
        print(f"Snapshot ERROR: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
