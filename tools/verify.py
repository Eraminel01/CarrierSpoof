#!/usr/bin/env python3
"""Source-level checks run locally and in CI before building."""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []


def check(cond, msg):
    if not cond:
        errors.append(msg)


def read(rel):
    return (ROOT / rel).read_text(encoding="utf-8")


def prop_values(text):
    values = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip()
    return values


# --- module.prop / version consistency -------------------------------------
mp = prop_values(read("module/module.prop"))
for key in ("id", "name", "version", "versionCode", "author", "description", "updateJson"):
    check(bool(mp.get(key)), f"module/module.prop missing '{key}'")
check(mp.get("id") == "carrier_spoof", "module id must be carrier_spoof")
check(re.match(r"^v?\d+\.\d+\.\d+$", mp.get("version", "")) is not None, "module version is not vX.Y.Z")
check(mp.get("versionCode", "").isdigit(), "module versionCode must be an integer")
check(
    re.match(r"^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/releases/latest/download/update\.json$",
             mp.get("updateJson", "")) is not None,
    "updateJson must be an HTTPS .../releases/latest/download/update.json URL",
)

index = read("module/webroot/index.html")
version = mp.get("version", "")
check(index.count(version) >= 2, f"WebUI version placeholders do not include {version}")

# --- hook versionCode sync -------------------------------------------------
gradle_text = read("hook/app/build.gradle")
hook_version_code = None
for line in gradle_text.splitlines():
    m = re.match(r"^\s*versionCode\s*(?:=\s*)?(\d+)(?:\D|$)", line)
    if m:
        hook_version_code = m.group(1)
        break
check(hook_version_code is not None, "could not read versionCode from hook/app/build.gradle")

common_text = read("module/common.sh")
m = re.search(r"^\s*(?:export\s+)?HOOK_VERSION_CODE\s*=\s*['\"]?(\d+)['\"]?", common_text, re.M)
common_hook_version_code = m.group(1) if m else None
check(common_hook_version_code is not None, "could not read HOOK_VERSION_CODE from module/common.sh")
if hook_version_code is not None and common_hook_version_code is not None:
    check(
        hook_version_code == common_hook_version_code,
        f"hook versionCode mismatch: hook/app/build.gradle={hook_version_code}, "
        f"module/common.sh HOOK_VERSION_CODE={common_hook_version_code}",
    )

# --- signing verification metadata -----------------------------------------
signer_file = ROOT / "hook/expected-signer.sha256"
check(signer_file.is_file(), "hook/expected-signer.sha256 missing")
if signer_file.is_file():
    tokens = [t for line in signer_file.read_text(encoding="utf-8").splitlines()
              for t in line.split("#", 1)[0].split()]
    check(len(tokens) == 1 and re.fullmatch(r"[0-9a-fA-F]{64}", tokens[0]) is not None,
          "hook/expected-signer.sha256 must contain exactly one pinned SHA-256 digest")

wrapper_props = prop_values(read("hook/gradle/wrapper/gradle-wrapper.properties"))
check(re.fullmatch(r"[0-9a-fA-F]{64}", wrapper_props.get("distributionSha256Sum", "")) is not None,
      "gradle-wrapper.properties missing valid distributionSha256Sum")

# --- profiles.js sanity + anchors ------------------------------------------
prof_text = read("module/webroot/profiles.js")
marker = "window.CARRIER_PROFILES="
pos = prof_text.find(marker)
check(pos != -1, "profiles.js does not define window.CARRIER_PROFILES")
if pos != -1:
    body = prof_text[pos + len(marker):].strip().rstrip(";")
    try:
        profiles = json.loads(body)
    except Exception as exc:
        errors.append(f"profiles.js JSON parse failed: {exc}")
        profiles = None
    if profiles:
        countries = profiles.get("countries", [])
        networks = profiles.get("networks", {})
        check(len(countries) == 250, f"expected 250 countries, got {len(countries)}")
        check(len(networks) >= 228, f"expected at least 228 MCC groups, got {len(networks)}")
        country_isos = {c[0] for c in countries if c}
        for country in countries:
            if not country or len(country) < 4:
                errors.append(f"malformed country entry: {country!r}")
                continue
            iso, _name, mccs, _region = country[:4]
            check(re.fullmatch(r"[a-z]{2}", iso) is not None, f"bad country iso {iso!r}")
            for mcc in [m for m in str(mccs).split(",") if m]:
                check(re.fullmatch(r"\d{3}", mcc) is not None, f"bad country MCC {mcc!r} for {iso}")
        count = 0
        for mcc, items in networks.items():
            check(re.match(r"^\d{3}$", mcc) is not None, f"bad MCC key {mcc!r}")
            for item in items:
                count += 1
                mnc, alpha, _subtitle, iso = (list(item) + ["", "", "", ""])[:4]
                numeric = mcc + mnc
                check(re.match(r"^\d{5,6}$", numeric) is not None, f"bad numeric {numeric!r}")
                check(re.match(r"^[A-Za-z0-9 ._+&()/-]{1,32}$", alpha) is not None, f"bad alpha {alpha!r} ({numeric})")
                check(not alpha.startswith("-"), f"alpha starts with hyphen: {alpha!r}")
                check(iso in country_isos, f"unknown iso {iso!r} for {numeric}")
        check(count >= 1500, f"too few carrier profiles: {count}")
        # Anchor entries used by the UI/tests and docs.
        anchors = {
            "310260": ("T-Mobile", "us"),
            "310030": ("AT&T", "us"),
            "311480": ("Verizon", "us"),
            "26201": ("Telekom", "de"),
            "23415": ("Vodafone UK", "gb"),
            "25001": ("MTS", "ru"),
            "25099": ("Beeline", "ru"),
        }
        found = {}
        for mcc, items in networks.items():
            for item in items:
                found[mcc + item[0]] = (item[1], item[3])
        for numeric, (alpha, iso) in anchors.items():
            got = found.get(numeric)
            check(got == (alpha, iso), f"profile anchor {numeric}: expected {(alpha, iso)}, got {got}")

notices = read("module/webroot/THIRD_PARTY_NOTICES.txt")
check("Google Sans Flex" in notices and "SIL OPEN FONT LICENSE" in notices,
      "THIRD_PARTY_NOTICES.txt missing Google Sans Flex SIL OFL attribution/license")
for asset in ("GoogleSansRounded.woff", "profiles.js"):
    check((ROOT / "module/webroot" / asset).is_file(), f"missing webroot asset {asset}")

# --- HTML structure / inline scripts ---------------------------------------
ids = []
for m in re.finditer(r'(?<![\w-])id\s*=\s*(?:"([^"]*)"|\'([^\']*)\')', index, re.IGNORECASE):
    ids.append(m.group(1) if m.group(1) is not None else m.group(2))
dups = sorted({i for i in ids if ids.count(i) > 1})
check(not dups, f"duplicate HTML ids: {dups}")

scripts = []
external_scripts = []
for m in re.finditer(r"<script\b([^>]*)>(.*?)</script\s*>", index, re.S | re.IGNORECASE):
    attrs, body = m.group(1), m.group(2)
    if re.search(r"\bsrc\s*=", attrs, re.IGNORECASE):
        external_scripts.append(attrs.strip())
    else:
        scripts.append(body)
check(len(scripts) == 2, f"expected 2 inline scripts, got {len(scripts)}")
check(any("profiles.js" in attrs for attrs in external_scripts),
      "index.html does not load external profiles.js script")

node = shutil.which("node")
if not node:
    errors.append("node is required for verification (needed for node --check on inline scripts)")
else:
    res = subprocess.run([node, "--version"], capture_output=True, text=True)
    if res.returncode != 0:
        errors.append(f"node --version failed: {res.stderr.strip()}")
    else:
        for i, script in enumerate(scripts):
            with tempfile.NamedTemporaryFile("w", suffix=".js", delete=False, encoding="utf-8") as fh:
                fh.write(script)
                path = fh.name
            try:
                res = subprocess.run([node, "--check", path], capture_output=True, text=True)
            finally:
                Path(path).unlink(missing_ok=True)
            check(res.returncode == 0, f"inline script #{i + 1} failed node --check: {res.stderr.strip()}")

# --- shell syntax / portability --------------------------------------------
bash_scripts = [ROOT / "build.sh", ROOT / "hook/build-hook.sh", ROOT / "hook/gen-release-keystore.sh"]
for sh in bash_scripts:
    res = subprocess.run(["bash", "-n", str(sh)], capture_output=True, text=True)
    check(res.returncode == 0, f"bash -n failed for {sh.relative_to(ROOT)}: {res.stderr.strip()}")

module_scripts = sorted((ROOT / "module").glob("*.sh")) + [ROOT / "module/META-INF/com/google/android/update-binary"]
sh_bin = shutil.which("sh")
if not sh_bin:
    errors.append("POSIX sh is required for verification (needed for sh -n on module scripts)")
else:
    shells = [("sh", sh_bin)]
    seen = {os.path.realpath(sh_bin)}
    for name in ("dash", "mksh"):
        path = shutil.which(name)
        if path and os.path.realpath(path) not in seen:
            shells.append((name, path))
            seen.add(os.path.realpath(path))
    for sh in module_scripts:
        for name, path in shells:
            res = subprocess.run([path, "-n", str(sh)], capture_output=True, text=True)
            check(res.returncode == 0, f"{name} -n failed for {sh.relative_to(ROOT)}: {res.stderr.strip()}")

# --- generated / secret files must not be tracked --------------------------
gitignore = read(".gitignore")
for ignored in ("update.json", "release-notes.md"):
    check(any(line.strip() == ignored or line.strip() == "/" + ignored for line in gitignore.splitlines()),
          f".gitignore missing root {ignored} entry")

if (ROOT / ".git").exists():
    tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files"], capture_output=True, text=True, check=True).stdout.splitlines()
    forbidden = [
        p for p in tracked
        if p.startswith("dist/")
        or p.startswith("hook/keystore/")
        or p in ("hook/keystore.properties", "module/CarrierSpoofHook.apk", "update.json", "release-notes.md")
        or p.endswith((".jks", ".keystore", ".p12", ".DS_Store"))
    ]
    check(not forbidden, f"generated/secret files are tracked: {forbidden}")

if errors:
    print("verify failed:", file=sys.stderr)
    for err in errors:
        print(" -", err, file=sys.stderr)
    sys.exit(1)

print("verify ok")
