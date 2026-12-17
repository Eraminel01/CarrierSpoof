# CarrierSpoof

[![Build](https://github.com/Eraminel01/CarrierSpoof/actions/workflows/build.yml/badge.svg)](https://github.com/Eraminel01/CarrierSpoof/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/Eraminel01/CarrierSpoof)](https://github.com/Eraminel01/CarrierSpoof/releases/latest)
[![License](https://img.shields.io/github/license/Eraminel01/CarrierSpoof)](LICENSE)
<a href="https://github.com/40ants/ai-badges">
  <img src="https://img.shields.io/badge/WARN-LLM%20GENERATED-FF6347"/>
</a>

KernelSU / APatch / Magisk module that spoofs per-SIM carrier identity (`gsm.sim.operator.*` and `gsm.operator.*`). It bundles an LSPosed hook for `com.android.phone` so Android's telephony stack reports the same values. Apps see the carrier you configure instead of the real SIM.

<p align="center">
  <img src="docs/banner.png" alt="CarrierSpoof" width="100%">
</p>

## Features

- Per-SIM numeric (MCC+MNC), ISO country, and operator name.
- Offline carrier picker with 1,561 networks across 250 countries.
- Optional `SubscriptionInfo` carrier-name spoof (off by default).
- LSPosed hook scoped only to `com.android.phone`.
- Re-applies values if telephony overwrites them.
- WebUI in KernelSU Manager.

## Requirements

- Android 10+
- KernelSU, APatch, or Magisk
- LSPosed

## Install

1. Flash the latest `carrier_spoof-v*.zip` from [Releases](../../releases/latest).
2. Reboot.
3. Enable **CarrierSpoof** in LSPosed with scope `com.android.phone`.
4. Reboot.
5. Open the module in KernelSU Manager to configure it.

To uninstall, remove the module in your manager; reboot if the hook or spoofed values persist.

## Usage

- **Choose carrier** opens the offline picker and fills numeric, ISO, and operator name for that SIM.
- **SIM 1 / SIM 2** fields take numeric (5–6 digits) and ISO country (2 letters). Operator names are edited when **Spoof carrier name** is enabled.
- **Same as SIM 1** copies SIM 1's values to SIM 2 and disables SIM 2's fields.
- **Spoof carrier name** enables the per-SIM operator name fields and uses each SIM's operator name for `SubscriptionInfo` `carrierName` / `displayName`. Operator names always go to `gsm.*.alpha`.
- **Save & apply** saves config and applies it. **Re-apply saved** applies stored values without saving.
- **Use MCC only** in the picker fills ISO plus the 3-digit MCC; add the MNC digits to make the numeric valid.

## Config

Path: `/data/adb/carrier_spoof/config.conf`

```ini
ENABLED=1
SLOT0_NUMERIC=310030
SLOT0_COUNTRY=us
SAME_AS_SLOT0=1
SLOT1_NUMERIC=310030
SLOT1_COUNTRY=us
SLOT0_ALPHA=T-Mobile
SLOT1_ALPHA=T-Mobile
SPOOF_CARRIER_NAME=0
```

- `ENABLED` — `1` applies spoofed values, `0` restores the cached real ones.
- `SLOT0_NUMERIC` / `SLOT1_NUMERIC` — MCC+MNC for each SIM.
- `SLOT0_COUNTRY` / `SLOT1_COUNTRY` — lowercase 2-letter ISO code.
- `SAME_AS_SLOT0` — `1` uses SIM 1's values on both.
- `SLOT0_ALPHA` / `SLOT1_ALPHA` — operator name for each SIM.
- `SPOOF_CARRIER_NAME` — `1` turns on SubscriptionInfo carrier-name spoofing.

Logs are in `/data/adb/carrier_spoof/service.log`.

## Build

```sh
./build.sh
```

Builds the hook APK and writes the module zip and standalone APK to `dist/`. Release signing uses a local keystore (gitignored), generated with `./hook/gen-release-keystore.sh`.

The carrier data is generated with `python3 tools/build_profiles.py` (pass `--refresh` to re-download upstream sources).

## Credits and license

MIT, see [LICENSE](LICENSE).

Profile data comes from MCC-MNC.dev (CC BY-SA 4.0), AOSP `MccTable` (Apache-2.0), and umpirsky/country-list (MIT). The bundled Google Sans Flex font subset is under the SIL OFL 1.1. See `module/webroot/THIRD_PARTY_NOTICES.txt` for the full notices.
