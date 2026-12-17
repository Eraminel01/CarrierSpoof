#!/usr/bin/env python3
"""Build module/webroot/profiles.js from public carrier datasets.

Sources:
  - MCC-MNC.dev networks + countries (CC BY-SA 4.0)
  - AOSP MccTable.java (Apache-2.0) for MCC -> ISO country mapping
  - umpirsky/country-list (MIT) for English country display names

Run from the repository root:

    python3 tools/build_profiles.py
    python3 tools/build_profiles.py --refresh
    python3 tools/build_profiles.py --source-dir /path/to/downloaded/src
    python3 tools/build_profiles.py --as-of 2026-01-01

The generated profiles.js keeps a stable "asOf" value: --as-of wins, then the
PROFILES_AS_OF environment variable, then the existing profiles.js value, and
finally DEFAULT_AS_OF. THIRD_PARTY_NOTICES.txt is checked in and is not
rewritten by this tool.
"""

import argparse
import base64
import collections
import datetime
import hashlib
import json
import os
import re
import sys
import unicodedata
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT_JS = ROOT / "module" / "webroot" / "profiles.js"
DEFAULT_AS_OF = "2026-01-01"
AS_OF_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")

SOURCES = {
    "networks": "https://mcc-mnc.dev/data/networks.min.json",
    "countries": "https://mcc-mnc.dev/data/countries.json",
    "mcctable": "https://android.googlesource.com/platform/frameworks/opt/telephony/"
                "+/refs/heads/main/src/java/com/android/internal/telephony/MccTable.java?format=TEXT",
    "country_names": "https://raw.githubusercontent.com/umpirsky/country-list/master/data/en/country.json",
}

ALPHA_RE = re.compile(r"^[A-Za-z0-9 ._+&()/-]{1,32}$")
NUMERIC_RE = re.compile(r"^\d{5,6}$")
MCC_RE = re.compile(r"^\d{3}$")
MNC_RE = re.compile(r"^\d{2,3}$")

TRANSLIT = {
    "ß": "ss", "ø": "o", "Ø": "O", "æ": "ae", "Æ": "AE", "œ": "oe", "Œ": "OE",
    "ł": "l", "Ł": "L", "đ": "d", "Đ": "D", "ð": "d", "Ð": "D", "þ": "th",
    "Þ": "Th", "ı": "i", "İ": "I", "ŋ": "ng", "Ŋ": "Ng",
    "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e",
    "ж": "zh", "з": "z", "и": "i", "й": "y", "к": "k", "л": "l", "м": "m",
    "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u",
    "ф": "f", "х": "kh", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "shch",
    "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
    "А": "A", "Б": "B", "В": "V", "Г": "G", "Д": "D", "Е": "E", "Ё": "E",
    "Ж": "Zh", "З": "Z", "И": "I", "Й": "Y", "К": "K", "Л": "L", "М": "M",
    "Н": "N", "О": "O", "П": "P", "Р": "R", "С": "S", "Т": "T", "У": "U",
    "Ф": "F", "Х": "Kh", "Ц": "Ts", "Ч": "Ch", "Ш": "Sh", "Щ": "Shch",
    "Ъ": "", "Ы": "Y", "Ь": "", "Э": "E", "Ю": "Yu", "Я": "Ya",
    "α": "a", "β": "v", "γ": "g", "δ": "d", "ε": "e", "ζ": "z", "η": "i",
    "θ": "th", "ι": "i", "κ": "k", "λ": "l", "μ": "m", "ν": "n", "ξ": "x",
    "ο": "o", "π": "p", "ρ": "r", "σ": "s", "ς": "s", "τ": "t", "υ": "y",
    "φ": "f", "χ": "ch", "ψ": "ps", "ω": "o",
    "Α": "A", "Β": "V", "Γ": "G", "Δ": "D", "Ε": "E", "Ζ": "Z", "Η": "I",
    "Θ": "Th", "Ι": "I", "Κ": "K", "Λ": "L", "Μ": "M", "Ν": "N", "Ξ": "X",
    "Ο": "O", "Π": "P", "Ρ": "R", "Σ": "S", "Τ": "T", "Υ": "Y", "Φ": "F",
    "Χ": "Ch", "Ψ": "Ps", "Ω": "O",
}

# Curated priority (1 = default) for major markets; overrides source rank.
POPULAR = {
    # United States
    "310260": 1, "310030": 2, "311480": 3, "310410": 4, "310120": 5, "310150": 6,
    # Canada
    "302610": 1, "302720": 2, "302220": 3, "302490": 4,
    # United Kingdom
    "23415": 1, "23430": 2, "23410": 3, "23420": 4, "23433": 5,
    # Germany
    "26201": 1, "26202": 2, "26203": 3, "26223": 4,
    # France
    "20801": 1, "20810": 2, "20820": 3, "20815": 4,
    # Russia
    "25001": 1, "25002": 2, "25020": 3, "25099": 4,
    # India
    "405840": 1, "40410": 2, "40445": 3, "405854": 4, "40420": 5,
    # China
    "46000": 1, "46001": 2, "46003": 3, "46011": 4,
    # Japan
    "44010": 1, "44020": 2, "44050": 3, "44000": 4,
    # South Korea
    "45005": 1, "45008": 2, "45006": 3,
    # Australia
    "50501": 1, "50502": 2, "50503": 3,
    # Brazil
    "72402": 1, "72405": 2, "72406": 3, "72410": 4,
    # Argentina
    "722310": 1, "722070": 2, "722010": 3, "722034": 4,
    # Singapore
    "52501": 1, "52505": 2, "52503": 3,
    # Hong Kong
    "45400": 1, "45402": 2, "45403": 3, "45406": 4,
    # Taiwan
    "46692": 1, "46697": 2, "46601": 3,
    # Thailand
    "52001": 1, "52003": 2, "52005": 3,
    # Indonesia
    "51010": 1, "51001": 2, "51011": 3,
    # Spain / Italy / Turkey / Ukraine / Poland / Netherlands / Sweden / Mexico
    "21401": 1, "21403": 2, "21407": 3,
    "22210": 1, "22288": 2, "22201": 3,
    "28601": 1, "28602": 2, "28603": 3,
    "25501": 1, "25502": 2, "25503": 3,
    "26001": 1, "26002": 2, "26006": 3,
    "20408": 1, "20412": 2, "20420": 3,
    "24001": 1, "24007": 2, "24008": 3,
    "334020": 1, "334030": 2, "334050": 3,
}


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def fetch(url, cache_dir, refresh=False):
    name = hashlib.sha1(url.encode()).hexdigest()[:12] + Path(url.split("?")[0]).name
    path = cache_dir / name
    meta_path = cache_dir / (name + ".meta.json")
    if refresh or not path.exists():
        cache_dir.mkdir(parents=True, exist_ok=True)
        req = urllib.request.Request(url, headers={"User-Agent": "CarrierSpoof-profiles-builder/1.0"})
        with urllib.request.urlopen(req, timeout=60) as resp:
            raw = resp.read()
        tmp_path = path.with_name(path.name + ".tmp")
        tmp_path.write_bytes(raw)
        tmp_path.replace(path)
    raw = path.read_bytes()
    data = base64.b64decode(raw) if url.endswith("?format=TEXT") else raw
    digest = sha256_hex(data)
    meta = {
        "url": url,
        "cacheFile": name,
        "rawSha256": sha256_hex(raw),
        "sha256": digest,
        "bytes": len(data),
    }
    meta_path.write_text(json.dumps(meta, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return data.decode("utf-8"), digest


def load_sources(source_dir, refresh=False):
    if source_dir:
        d = Path(source_dir)
        files = {
            "networks": d / "mccmncdev_networks.min.json",
            "countries": d / "mccmncdev_countries.json",
            "mcctable": d / "MccTable.java",
            "country_names": d / "umpirsky-en.json",
        }
        loaded = {}
        for key, path in files.items():
            raw = path.read_bytes()
            loaded[key] = (raw.decode("utf-8"), sha256_hex(raw))
        return loaded
    cache = ROOT / "tools" / ".cache" / "profiles"
    return {key: fetch(url, cache, refresh=refresh) for key, url in SOURCES.items()}


def resolve_as_of(cli_value):
    if cli_value:
        value = cli_value
    elif os.environ.get("PROFILES_AS_OF"):
        value = os.environ["PROFILES_AS_OF"]
    else:
        value = None
        if OUT_JS.exists():
            m = re.search(r'"asOf"\s*:\s*"(\d{4}-\d{2}-\d{2})"', OUT_JS.read_text(encoding="utf-8"))
            if m:
                value = m.group(1)
        if not value:
            value = DEFAULT_AS_OF
    if not AS_OF_RE.match(value):
        sys.exit(f"invalid as-of date {value!r}; expected YYYY-MM-DD")
    try:
        datetime.date.fromisoformat(value)
    except ValueError:
        sys.exit(f"invalid as-of date {value!r}; expected a real calendar date")
    return value


def clean_alpha(value):
    if not value:
        return ""
    s = str(value)
    s = "".join(TRANSLIT.get(ch, ch) for ch in s)
    s = unicodedata.normalize("NFKD", s)
    s = "".join(ch for ch in s if not unicodedata.combining(ch))
    s = s.replace("’", "'").replace("‘", "'").replace("“", " ").replace("”", " ")
    s = re.sub(r"[^A-Za-z0-9 ._+&()/-]", " ", s)
    s = re.sub(r"\s+", " ", s).strip(" ._-/")
    s = s.lstrip("-").strip()
    if len(s) > 32:
        s = s[:32].rstrip(" ._-/")
    return s


def clean_subtitle(value):
    s = str(value or "").replace("\u0000", " ")
    s = re.sub(r"[\x00-\x1f\x7f]", " ", s)
    s = re.sub(r"\s+", " ", s).strip()
    return s[:64]


def pick_alpha(row, numeric):
    for field in ("brand", "operator"):
        v = clean_alpha(row.get(field))
        if v and ALPHA_RE.match(v) and not v.startswith("-"):
            return v
    return "Carrier " + numeric


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--source-dir", help="directory with mccmncdev_networks.min.json, mccmncdev_countries.json, MccTable.java, umpirsky-en.json")
    ap.add_argument("--refresh", action="store_true", help="ignore the local source cache and re-download upstream files")
    ap.add_argument("--as-of", help="date stamp written to profiles.js (YYYY-MM-DD); defaults to existing profiles.js value or PROFILES_AS_OF")
    args = ap.parse_args()

    as_of = resolve_as_of(args.as_of)
    src = load_sources(args.source_dir, refresh=args.refresh)
    for key in SOURCES:
        text, digest = src[key]
        print(f"source {key}: sha256 {digest} ({len(text.encode('utf-8'))} bytes)")
    networks = json.loads(src["networks"][0])
    mcc_countries = json.loads(src["countries"][0])
    country_names_raw = json.loads(src["country_names"][0])
    mcc_table_text = src["mcctable"][0]

    mcc_iso = {}
    mcc_entries = 0
    for mcc, iso, digits in re.findall(r'new MccEntry\(\s*(\d+)\s*,\s*"([a-zA-Z]{2})"\s*,\s*(\d+)', mcc_table_text):
        mcc_iso[mcc] = iso.lower()
        mcc_entries += 1
    if mcc_entries < 200:
        sys.exit(f"MccTable parse failed: only {mcc_entries} entries")

    country_names = {k.upper(): v for k, v in country_names_raw.items()}
    region_by_iso = {}
    for c in mcc_countries:
        iso = (c.get("iso2") or "").upper()
        if len(iso) == 2 and c.get("region"):
            region_by_iso[iso] = str(c["region"]).strip().title()

    countries = {}
    for iso, name in country_names.items():
        if len(iso) != 2:
            continue
        countries[iso] = {"iso": iso.lower(), "name": name, "region": region_by_iso.get(iso, "Other"), "mccs": set()}
    # Kosovo is not in ISO 3166-1 but has its own MCC and is listed by MCC-MNC.dev.
    countries.setdefault("XK", {"iso": "xk", "name": "Kosovo", "region": region_by_iso.get("XK", "Europe"), "mccs": set()})

    for mcc, iso in mcc_iso.items():
        key = iso.upper()
        if key in countries:
            countries[key]["mccs"].add(mcc)

    # Operator rows: National + Operational only.
    by_numeric = {}
    for row in networks:
        if row.get("type") != "National" or row.get("status") != "Operational":
            continue
        mcc = str(row.get("mcc") or "")
        mnc = str(row.get("mnc") or "")
        numeric = str(row.get("plmn") or "")
        if not (MCC_RE.match(mcc) and MNC_RE.match(mnc) and NUMERIC_RE.match(numeric)):
            continue
        if numeric != mcc + mnc:
            continue
        if mcc in ("001", "901", "999"):
            continue
        # Prefer Android's own MCC -> ISO table so shared MCCs/territories land in
        # the right country (e.g. 310260 T-Mobile US is labelled PR by the source).
        iso = mcc_iso.get(mcc)
        if not iso:
            c = row.get("country") or {}
            iso = str(c.get("iso2") or "").lower()
            if iso == "ge-ab":
                iso = "ge"
        if len(iso) != 2 or iso.upper() not in countries:
            continue
        alpha = pick_alpha(row, numeric)
        if not ALPHA_RE.match(alpha) or alpha.startswith("-"):
            sys.exit(f"sanitized alpha failed validation: {alpha!r} ({numeric})")
        subtitle = clean_subtitle(row.get("operator") or row.get("brand") or "")
        if subtitle.lower() == alpha.lower():
            subtitle = ""
        candidate = {
            "numeric": numeric, "mcc": mcc, "mnc": mnc, "iso": iso,
            "alpha": alpha, "subtitle": subtitle,
            "rank": (row.get("enrichment") or {}).get("rank"),
            "has_brand": bool(row.get("brand")),
        }
        prev = by_numeric.get(numeric)
        if prev is None:
            by_numeric[numeric] = candidate
        else:
            # Duplicate PLMN: keep the row whose source country agrees with MccTable.
            row_iso = str((row.get("country") or {}).get("iso2") or "").lower()
            if row_iso == iso and prev["iso"] != iso:
                by_numeric[numeric] = candidate

    # Kosovo uses MCC 221, but only attach it when MccTable maps 221 to Kosovo.
    if mcc_iso.get("221") == "xk":
        countries["XK"]["mccs"].add("221")

    per_country = collections.defaultdict(list)
    for r in by_numeric.values():
        per_country[r["iso"]].append(r)
        countries[r["iso"].upper()]["mccs"].add(r["mcc"])

    def sort_key(r):
        rank = r["rank"] if isinstance(r["rank"], (int, float)) else 99
        return (POPULAR.get(r["numeric"], 999), rank, not r["has_brand"], r["numeric"])

    for lst in per_country.values():
        lst.sort(key=sort_key)

    network_groups = collections.defaultdict(list)
    for numeric in sorted(by_numeric):
        r = by_numeric[numeric]
        network_groups[r["mcc"]].append([r["mnc"], r["alpha"], r["subtitle"], r["iso"]])
    for mcc in network_groups:
        network_groups[mcc].sort(key=lambda item: (POPULAR.get(mcc + item[0], 999), item[0]))

    country_list = []
    for iso in sorted(countries):
        c = countries[iso]
        mccs = sorted(m for m in c["mccs"] if MCC_RE.match(m))
        country_list.append([c["iso"], c["name"], ",".join(mccs), c["region"]])

    payload = {
        "v": 1,
        "asOf": as_of,
        "countries": country_list,
        "networks": {k: network_groups[k] for k in sorted(network_groups)},
    }

    # --- Validation anchors ---
    def find(numeric):
        for mcc, items in payload["networks"].items():
            for mnc, alpha, subtitle, iso in items:
                if mcc + mnc == numeric:
                    return alpha, iso
        return None

    anchors = {
        "310260": ("T-Mobile", "us"),
        "310030": ("AT&T", "us"),
        "311480": ("Verizon", "us"),
        "26201": ("Telekom", "de"),
        "26202": ("Vodafone", "de"),
        "23415": ("Vodafone UK", "gb"),
        "25001": ("MTS", "ru"),
        "25099": ("Beeline", "ru"),
        "25020": ("Tele2", "ru"),
        "26223": ("1&1", "de"),
        "405840": ("Jio", "in"),
    }
    errors = []
    for numeric, (alpha, iso) in anchors.items():
        got = find(numeric)
        if not got:
            errors.append(f"missing anchor {numeric}")
        elif got[1] != iso or got[0].lower() != alpha.lower():
            errors.append(f"anchor {numeric}: got {got}, expected {(alpha, iso)}")
    for mcc, items in payload["networks"].items():
        for mnc, alpha, subtitle, iso in items:
            if not NUMERIC_RE.match(mcc + mnc):
                errors.append(f"bad numeric {mcc}{mnc}")
            if not ALPHA_RE.match(alpha) or alpha.startswith("-"):
                errors.append(f"bad alpha {alpha!r} for {mcc}{mnc}")
            if len(iso) != 2 or iso.upper() not in countries:
                errors.append(f"bad iso {iso!r} for {mcc}{mnc}")
    country_mcc_owner = {}
    for iso, c in countries.items():
        if not c["mccs"]:
            continue
        for mcc in sorted(c["mccs"]):
            if not MCC_RE.match(mcc):
                errors.append(f"bad country MCC {mcc!r} for {iso}")
            if mcc in country_mcc_owner and country_mcc_owner[mcc] != iso:
                errors.append(f"MCC {mcc} assigned to both {country_mcc_owner[mcc]} and {iso}")
            country_mcc_owner[mcc] = iso
            mapped = mcc_iso.get(mcc)
            if mapped is not None and mapped != c["iso"]:
                errors.append(f"country {iso} claims MCC {mcc}, but MccTable maps it to {mapped}")
            if mapped is None and not any(
                r["mcc"] == mcc and r["iso"] == c["iso"] for r in by_numeric.values()
            ):
                errors.append(f"country {iso} claims MCC {mcc} with no matching network or MccTable entry")
    count = len(by_numeric)
    if count < 1500:
        errors.append(f"too few profiles: {count}")
    if len(country_list) != 250:
        errors.append(f"expected 250 countries, got {len(country_list)}")
    if len(network_groups) < 228:
        errors.append(f"too few MCC groups: {len(network_groups)}")
    if errors:
        sys.exit("validation failed:\n  " + "\n  ".join(errors[:20]))

    j = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    header = (
        "/*!\n"
        " * CarrierSpoof offline carrier profiles.\n"
        " * Data: MCC-MNC.dev (https://mcc-mnc.dev) - CC BY-SA 4.0.\n"
        " * Modified: national operational networks only; MCC->ISO from AOSP MccTable\n"
        " * (Apache-2.0); country names from umpirsky/country-list (MIT); sanitized.\n"
        " * See THIRD_PARTY_NOTICES.txt. Built " + payload["asOf"] + ".\n"
        " */\n"
    )
    OUT_JS.write_text(header + "window.CARRIER_PROFILES=" + j + ";\n", encoding="utf-8")

    raw = OUT_JS.stat().st_size
    import gzip
    gz = len(gzip.compress(OUT_JS.read_bytes(), 9))
    print(f"profiles: {count} networks, {len(country_list)} countries, {len(network_groups)} MCC groups")
    print(f"wrote {OUT_JS.relative_to(ROOT)} ({raw} bytes, gzip {gz})")


if __name__ == "__main__":
    main()
