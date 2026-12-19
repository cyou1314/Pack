#!/usr/bin/env python3
"""Offline consistency check for explicitly synthetic signing metadata.

Do not pass real profiles, signing dumps, key material, credentials or accounts.
This program cannot establish platform authenticity, signing or persistence.
"""
import datetime as dt
import json
import re
import sys
from pathlib import Path

MAX_BYTES = 16 * 1024
TEAM = re.compile(r"[A-Z0-9]{10}")
BUNDLE = re.compile(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+")
SIGNER = re.compile(r"fixture-signer-[a-z0-9-]{1,40}")
DATE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
PASS = "SYNTHETIC_METADATA_CONSISTENT_ONLY"
KEYS = {
    "record": {"schema", "synthetic", "as_of", "expected", "app", "profile"},
    "expected": {"bundle_id", "team_id", "app_prefix", "default_group"},
    "app": {"bundle_id", "team_id", "app_id", "groups", "debug", "signer_class", "signer_label"},
    "profile": {"team_id", "kind", "app_id", "allowed_groups", "debug", "expires", "signer_labels"},
}


class Refused(ValueError):
    pass


def refuse(code):
    raise Refused(code)


def unique_pairs(pairs):
    value = {}
    for k, v in pairs:
        if k in value:
            refuse("DUPLICATE_FIELD")
        value[k] = v
    return value


def parse(raw):
    if len(raw) > MAX_BYTES:
        refuse("INPUT_TOO_LARGE")
    try:
        return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_pairs)
    except Refused:
        raise
    except (ValueError, RecursionError):
        refuse("INVALID_JSON")


def shaped(who, value):
    if type(value) is not dict or value.keys() != KEYS[who]:
        refuse("UNEXPECTED_FIELDS")
    return value


def string(value, regex):
    if type(value) is not str or len(value) > 255 or regex.fullmatch(value) is None:
        refuse("INVALID_FIELD")
    return value


def date(value):
    try:
        return dt.date.fromisoformat(string(value, DATE))
    except Refused:
        raise
    except ValueError:
        refuse("INVALID_DATE")


def strings(value, size):
    if (type(value) is not list or not 1 <= len(value) <= size
            or any(type(x) is not str or len(x) > 255 for x in value)
            or len(set(value)) != len(value)):
        refuse("INVALID_LIST")
    return value


def check(record):
    shaped("record", record)
    if record["schema"] != "pack-synthetic-signing-v1" or record["synthetic"] is not True:
        refuse("SYNTHETIC_INPUT_REQUIRED")
    e, a, p = (shaped(k, record[k]) for k in ("expected", "app", "profile"))
    day, expires = date(record["as_of"]), date(p["expires"])
    if expires <= day:
        refuse("PROFILE_NOT_VALID_ON_FIXTURE_DATE")
    bundle = string(e["bundle_id"], BUNDLE)
    if bundle == "com.cyou.pack.trial":
        refuse("TRIAL_BUNDLE_NOT_RELEASE_METADATA")
    team = string(e["team_id"], TEAM)
    prefix = string(e["app_prefix"], TEAM)
    app_id = prefix + "." + bundle
    owned_group = string(e["default_group"], BUNDLE)
    if not owned_group.startswith(prefix + "."):
        refuse("EXPECTED_GROUP_OUTSIDE_PREFIX")
    if a["bundle_id"] != bundle or a["team_id"] != team or p["team_id"] != team:
        refuse("BUNDLE_OR_TEAM_MISMATCH")
    if a["app_id"] != app_id or p["app_id"] != app_id:
        refuse("APP_ID_MISMATCH")
    if a["debug"] is not False or p["debug"] is not False:
        refuse("DEBUG_NOT_DISABLED")
    if a["signer_class"] != "developer-id-application" or p["kind"] != "developer-id":
        refuse("WRONG_SIGNER_CLASS")
    if strings(a["groups"], 1) != [owned_group]:
        refuse("WRONG_DEFAULT_GROUP")
    allowed = strings(p["allowed_groups"], 2)
    if set(allowed) - {owned_group, prefix + ".*"}:
        refuse("PROFILE_GROUP_OUT_OF_SCOPE")
    if owned_group not in allowed and prefix + ".*" not in allowed:
        refuse("DEFAULT_GROUP_NOT_AUTHORIZED")
    signer = string(a["signer_label"], SIGNER)
    signers = [string(x, SIGNER) for x in strings(p["signer_labels"], 8)]
    if signer not in signers:
        refuse("SIGNER_LABEL_NOT_AUTHORIZED")
    return PASS


def main(args):
    if len(args) != 1:
        print("Usage: check_pack_signing_metadata.py SYNTHETIC_FIXTURE.json", file=sys.stderr)
        return 2
    try:
        path = Path(args[0])
        if path.is_symlink() or not path.is_file():
            refuse("FIXTURE_NOT_REGULAR")
        with path.open("rb") as f:
            value = check(parse(f.read(MAX_BYTES + 1)))
    except Refused as error:
        print(f"SYNTHETIC_METADATA_REFUSED {error}", file=sys.stderr)
        return 1
    except OSError:
        print("SYNTHETIC_METADATA_REFUSED FIXTURE_UNREADABLE", file=sys.stderr)
        return 1
    print(value)
    print("UNVERIFIED actual_signature profile_authenticity notarization keychain oauth persistence")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
