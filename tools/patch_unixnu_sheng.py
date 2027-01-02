#!/usr/bin/env python3
"""Patch a fresh UniXNU-sheng checkout for a macOS storage on a GPT 'unixnu' partition.

Minimal changes:
  * drivers/ShengUfs/RootLayout.h: GPT partition name "userdata" -> "unixnu".
  * board.toml: [userdata] first_lba/last_lba -> the new unixnu partition geometry
    (same arithmetic as UniXNU/scripts/dual_sys/gpt.py split), and data_gib ->
    the selected Data seed size.

The [userdata] section name is intentionally kept so the current UniXNU build
scripts work unchanged; only the partition name used by the XNU driver and the
LBA/capacity values are changed.  Run on a fresh checkout; the script refuses
to guess if the expected upstream layout is missing.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import tomllib

MIB = 1 << 20
GIB = 1 << 30
ROOT_RESERVE_GIB = 20
MIN_PARTITION_GIB = 64
MIN_DATA_GIB = 8


class PatchError(RuntimeError):
    pass


DEVICE_SOURCE_COMMIT = "68e4e530477c6629341bcb4603cd3306bd337d9f"
NATIVEMETAL_SOURCE_COMMIT = "19d7e705ad716b3659908a7bc2eb7536de0b65e0"


def run_git(args: list[str], cwd: Path) -> subprocess.CompletedProcess:
    result = subprocess.run(["git", *args], cwd=str(cwd), capture_output=True, text=True)
    if result.returncode != 0:
        raise PatchError(
            f"git {' '.join(args)} failed (exit {result.returncode}):\n"
            f"{result.stdout[-2000:]}\n{result.stderr[-2000:]}"
        )
    return result


def pin_main_sources(device_dir: Path) -> None:
    """Pin sources to the exact commits the 289 GiB root image was built from.

    The macos-15 workflow in this fork checks out UniXNU-sheng v1.0.2 and
    NativeMetal 6e484f52; this build needs the main commits used by the
    locally generated 289 GiB root image.  Replace both checkouts in place,
    including the device submodules, before patching.
    """
    repo_root = device_dir.resolve().parent

    def fetch_commit(repo: Path, sha: str, label: str) -> None:
        try:
            run_git(["-C", str(repo), "fetch", "--depth", "1", "origin", sha], repo_root)
        except PatchError as exc:
            print(f"{label}: fetch of {sha} failed, trying origin/main instead: {exc}", flush=True)
            run_git(["-C", str(repo), "fetch", "--depth", "1", "origin", "main"], repo_root)
            fetched = run_git(["-C", str(repo), "rev-parse", "FETCH_HEAD"], repo_root).stdout.strip()
            if fetched != sha:
                raise PatchError(
                    f"{label}: origin/main is {fetched}, expected pinned commit {sha}; "
                    "refusing to build a different revision"
                ) from exc
        run_git(["-C", str(repo), "checkout", "--force", "FETCH_HEAD"], repo_root)
        head = run_git(["-C", str(repo), "rev-parse", "HEAD"], repo_root).stdout.strip()
        if head != sha:
            raise PatchError(f"{label}: checked out {head}, expected {sha}")
        print(f"{label} pinned to {head}", flush=True)

    fetch_commit(device_dir, DEVICE_SOURCE_COMMIT, "UniXNU-sheng")
    run_git(["-C", str(device_dir), "submodule", "sync", "--recursive"], repo_root)
    run_git(["-C", str(device_dir), "submodule", "update", "--init", "--recursive", "--force"], repo_root)
    submodule_head = run_git(["-C", str(device_dir / "drivers/ShengUfs"), "rev-parse", "HEAD"], repo_root).stdout.strip()
    print(f"ShengUfs submodule pinned to {submodule_head}", flush=True)

    native_metal = repo_root / "NativeMetal"
    if (native_metal / ".git").exists():
        fetch_commit(native_metal, NATIVEMETAL_SOURCE_COMMIT, "NativeMetal")
    else:
        print(f"NativeMetal checkout not found at {native_metal}; keeping caller tree", flush=True)


def apply_bootreset_patch(device_dir: Path) -> None:
    """Clear the SDAM 'bootloader' restart reason before macOS restarts or halts.

    Upstream v1.0.2/main still write the persistent reboot-reason cell when
    uefi-watchdog=1, so ABL sends the next boot to fastboot.  Apply the
    huanmeng fix (BootReset.c platform_halt_restart clears the cell) before
    compiling the kernel.  The patch is part of this fork, not an upstream
    change; it is applied to the freshly checked-out device source.
    """
    patch_path = Path(__file__).resolve().parents[1] / "patches" / "bootreset-clear-fastboot-flag.patch"
    if not patch_path.is_file():
        raise PatchError(f"BootReset patch not found: {patch_path}")
    # macOS's old patch does not strip trailing CRs from a CRLF patch file;
    # hand it an LF copy regardless of how the file was stored.
    patch_bytes = patch_path.read_bytes().replace(b"\r\n", b"\n").replace(b"\r", b"\n")
    with tempfile.NamedTemporaryFile(prefix="bootreset-", suffix=".patch", delete=False) as handle:
        handle.write(patch_bytes)
        normalized_patch = Path(handle.name)
    try:
        result = subprocess.run(
            ["patch", "-p1", "-N", "-i", str(normalized_patch)],
            cwd=str(device_dir),
            capture_output=True,
            text=True,
        )
    finally:
        normalized_patch.unlink(missing_ok=True)
    if result.returncode != 0:
        raise PatchError(f"BootReset patch failed:\n{result.stdout}\n{result.stderr}")
    target = device_dir / "package" / "BootReset.c"
    if not target.is_file() or "boot_reset_clear_bootloader" not in target.read_text(errors="replace"):
        raise PatchError("BootReset patch did not produce boot_reset_clear_bootloader")
    print("applied BootReset SDAM clear patch to package/BootReset.c")


def apply_bluetooth_sleep_fix(device_dir: Path) -> None:
    """Backport Huanmeng's Bluetooth DarkWake sleep-lock recovery onto the pinned source.

    The 2026-12-31 image was built from UniXNU-sheng 68e4e530, which predates
    Huanmeng's fix(bluetooth) commits 25f2cf2 and ec94466.  The on-device report
    (2027-01-01) showed bluetoothd exiting code 1 and wedging in Unknown/v0 c0
    after DarkWake.  Apply the net change of both commits to the freshly checked-out
    device source, plus the small companion wiring that does not exist at the pin:
    BootDiagExport.c [bluetooth sleep] rows, the ShengSleep sheng_sleep_phase
    variable (0 awake, 1 preparing, 2 pre-halt), and the builder's source list.
    """
    patch_path = Path(__file__).resolve().parents[1] / "patches" / "bluetooth-darkwake-sleep-recovery.patch"
    if not patch_path.is_file():
        raise PatchError(f"Bluetooth sleep recovery patch not found: {patch_path}")
    patch_text = patch_path.read_bytes().replace(b"\r\n", b"\n").replace(b"\r", b"\n").decode("utf-8")
    result = subprocess.run(
        ["git", "-C", str(device_dir), "apply", "--whitespace=nowarn", "-"],
        input=patch_text,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise PatchError(
            f"Bluetooth sleep recovery patch failed:\n{result.stdout}\n{result.stderr}"
        )
    probe = device_dir / "package" / "BluetoothProbe.cpp"
    policy = device_dir / "package" / "BluetoothSleepPolicy.h"
    sleep = device_dir / "package" / "ShengSleep.cpp"
    for path in (probe, policy, sleep):
        if not path.is_file():
            raise PatchError(f"Bluetooth sleep recovery patch did not produce {path}")
    probe_text = probe.read_text(errors="replace")
    for marker in ("BluetoothSleepPolicy.h", "sheng_bt_should_resume_for_work",
                   "sheng_bt_close_grace_ms", "sheng_bt_should_recover_core",
                   "sheng_bluetooth_sleep_stats", "sheng_sleep_phase"):
        if marker not in probe_text:
            raise PatchError(f"BluetoothProbe.cpp missing {marker!r} after Bluetooth sleep patch")
    export_text = (device_dir / "package" / "BootDiagExport.c").read_text(errors="replace")
    if "sheng_bluetooth_sleep_stats" not in export_text or "[bluetooth sleep]" not in export_text:
        raise PatchError("BootDiagExport.c missing [bluetooth sleep] export after Bluetooth sleep patch")
    sleep_text = sleep.read_text(errors="replace")
    for marker in ("volatile uint32_t sheng_sleep_phase;", "&sheng_sleep_phase, 2u",
                   "&sheng_sleep_phase, 1u", "&sheng_sleep_phase, 0u"):
        if marker not in sleep_text:
            raise PatchError(f"ShengSleep.cpp missing {marker!r} after Bluetooth sleep patch")
    builder_text = (device_dir / "scripts" / "build-gop-legacy-display-27.py").read_text(errors="replace")
    if "BluetoothSleepPolicy.h" not in builder_text:
        raise PatchError("build-gop-legacy-display-27.py missing BluetoothSleepPolicy.h in its source list")
    print("applied Bluetooth DarkWake sleep recovery (Huanmeng 25f2cf2 + ec94466, pin-adapted)", flush=True)


def compute_geometry(userdata: dict, partition_gib: int) -> dict:
    if partition_gib < MIN_PARTITION_GIB:
        raise PatchError(
            f"partition size {partition_gib} GiB is too small; need at least "
            f"{MIN_PARTITION_GIB} GiB (16.4 GiB root images + logs/headroom)"
        )
    try:
        first = int(userdata["first_lba"])
        last = int(userdata["last_lba"])
        sector = int(userdata.get("lba_bytes", 4096))
    except (KeyError, TypeError, ValueError) as exc:
        raise PatchError("board.toml [userdata] needs integer first_lba/last_lba/lba_bytes") from exc
    if sector <= 0 or MIB % sector:
        raise PatchError(f"unsupported lba_bytes {sector} for 1 MiB alignment")
    align = MIB // sector
    if align <= 0:
        raise PatchError(f"lba_bytes {sector} is too large")
    end = ((last + 1) // align) * align - 1
    size_bytes = partition_gib * GIB
    if size_bytes % sector:
        raise PatchError("partition size is not aligned to lba_bytes")
    start = end + 1 - size_bytes // sector
    if start <= first or (start - first) * sector < MIB:
        raise PatchError(
            f"{partition_gib} GiB unixnu partition leaves no usable userdata "
            f"(original userdata {first}..{last})"
        )
    return {
        "old_userdata_first_lba": first,
        "old_userdata_last_lba": last,
        "lba_bytes": sector,
        "unixnu_first_lba": start,
        "unixnu_last_lba": end,
        "unixnu_bytes": size_bytes,
        "new_userdata_end_lba": start - 1,
        "new_userdata_bytes": (start - first) * sector,
    }


def patch_board_text(text: str, first_lba: int, last_lba: int, data_gib: int) -> str:
    lines = text.splitlines(keepends=True)
    section = None
    seen_first = seen_last = seen_data = 0
    out: list[str] = []

    for raw in lines:
        newline = "\n" if raw.endswith("\n") else ""
        body = raw[:-1] if raw.endswith("\n") else raw
        stripped = body.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            header = stripped[1:-1].strip()
            if len(header) >= 2 and header[0] == '"' and header[-1] == '"' and header.count('"') == 2:
                header = header[1:-1]
            section = header
        if section == "userdata":
            match = re.match(r'^(\s*)"?first_lba"?\s*=\s*\d+(.*)$', body)
            if match:
                body = f'{match.group(1)}"first_lba" = {first_lba}{match.group(2)}'
                seen_first += 1
            else:
                match = re.match(r'^(\s*)"?last_lba"?\s*=\s*\d+(.*)$', body)
                if match:
                    body = f'{match.group(1)}"last_lba" = {last_lba}{match.group(2)}'
                    seen_last += 1
        match = re.match(r'^(\s*)"?data_gib"?\s*=\s*\d+(.*)$', body)
        if match:
            body = f'{match.group(1)}"data_gib" = {data_gib}{match.group(2)}'
            seen_data += 1
        out.append(body + newline)

    if seen_first != 1 or seen_last != 1:
        raise PatchError(
            f"board.toml: expected one first_lba and last_lba in [userdata], "
            f"found first={seen_first} last={seen_last}"
        )
    if seen_data < 1:
        raise PatchError("board.toml: no data_gib entries found to update")
    return "".join(out)


def patch_root_layout_text(text: str) -> str:
    old = 'static const char wanted[] = "userdata";'
    new = 'static const char wanted[] = "unixnu";'
    if text.count(old) == 1:
        return text.replace(old, new, 1)
    if text.count(new) == 1 and old not in text:
        return text  # idempotent rerun on an already patched tree
    raise PatchError(
        'RootLayout.h: expected exactly one `static const char wanted[] = "userdata";` line'
    )


def enable_macos_gpu_power_args(text: str) -> str:
    """Enable the stock ACD GPU power feature for the macOS 27.3 entry.

    ACD is already implemented in the pinned UniXNU-sheng GPU driver and has
    been hardware-tested by the huanmeng project on sheng 12GB.  gpu-ifpc=1 is
    intentionally not enabled: the mi6spro v21 tuning notes report that it can
    hang the GPU during the first desktop composition.  Target exactly the
    macOS override command line, identified by also carrying gpu-addon=1 and
    fingerprint=1.
    """
    lines = text.splitlines(keepends=True)
    hits = 0
    for index, raw in enumerate(lines):
        if ('"kernel_args"' in raw and '"gpu-addon=1"' in raw
                and '"fingerprint=1"' in raw):
            has_acd = '"gpu-acd=1"' in raw
            if '"gpu-ifpc=1"' in raw:
                raise PatchError("board.toml: unexpected gpu-ifpc=1 in the macOS kernel_args")
            if has_acd:
                hits += 1
                continue
            old = '"gpu-addon=1"'
            raw = raw.replace(old, '"gpu-addon=1", "gpu-acd=1"', 1)
            lines[index] = raw
            hits += 1
    if hits != 1:
        raise PatchError(
            f"board.toml: expected one macOS kernel_args entry with gpu-addon and fingerprint, found {hits}"
        )
    return "".join(lines)


def enable_dpu_layers_arg(text: str) -> str:
    """Use a single compositing layer on the internal display (huanmeng daily config).

    Huanmeng's hardware-tested stable configuration with gpu-acd=1
    sets dpu-layers=1.  Keep the display to one layer to avoid the
    multi-layer/GPU-power interaction seen as slow wake and browser stalls.
    """
    lines = text.splitlines(keepends=True)
    hits = 0
    for index, raw in enumerate(lines):
        if ('"kernel_args"' in raw and '"gpu-addon=1"' in raw
                and '"gpu-acd=1"' in raw
                and '"fingerprint=1"' in raw):
            if '"dpu-layers=1"' in raw:
                hits += 1
                continue
            if '"dpu-layers=' in raw:
                raise PatchError("board.toml: an unexpected dpu-layers value is already present")
            old = '"fingerprint=1"'
            raw = raw.replace(old, '"fingerprint=1", "dpu-layers=1"', 1)
            lines[index] = raw
            hits += 1
    if hits != 1:
        raise PatchError(
            f"board.toml: expected one macOS kernel_args entry with gpu acd and fingerprint, found {hits}"
        )
    return "".join(lines)


def enable_thermal_monitor_args(text: str) -> str:
    """Enable the board's read-only SM8550 thermal probe for the monitor widget.

    The probe is compiled into UniXNU-sheng but off by default.  `thermal=1`
    maps the three TSENS controllers and lets the boot log sample them;
    `thermal-ms=1000` adds the sampler thread so the live
    kern.unixnu_disp_diag rows ([thermal] and [thermal lmh]) stay fresh.
    No sensor register is written and no existing thermal policy is enabled;
    this only turns on telemetry, so the stock CPU/GPU behaviour is unchanged.
    """
    lines = text.splitlines(keepends=True)
    hits = 0
    for index, raw in enumerate(lines):
        if ('"kernel_args"' in raw and '"gpu-addon=1"' in raw
                and '"fingerprint=1"' in raw and '"dpu-layers=1"' in raw):
            if '"thermal=1"' in raw and '"thermal-ms=1000"' in raw:
                hits += 1
                continue
            if '"thermal=' in raw or '"thermal-ms=' in raw:
                raise PatchError("board.toml: an unexpected thermal argument is already present")
            old = '"dpu-layers=1"'
            raw = raw.replace(old, '"dpu-layers=1", "thermal=1", "thermal-ms=1000"', 1)
            lines[index] = raw
            hits += 1
    if hits != 1:
        raise PatchError(
            f"board.toml: expected one macOS kernel_args entry with dpu-layers and fingerprint, found {hits}"
        )
    return "".join(lines)


def tune_macos_stability_args(text: str) -> str:
    """Drop the conflicting display/sensor switches identified by mi6spro v21.

    The reference tuning notes report that dpu-ubwc=2 and als=2 caused 120 Hz
    frame drops / fence waits and Wi-Fi or sensor conflicts on the same sheng
    board.  Keep dpu-layers=1 (our shim-gated DPU combination) and leave all
    other display arguments untouched; this only removes the two known-bad
    switches from the macOS 27.3 override entry.
    """
    lines = text.splitlines(keepends=True)
    hits = 0
    for index, raw in enumerate(lines):
        if ('"kernel_args"' in raw and '"gpu-addon=1"' in raw
                and '"fingerprint=1"' in raw and '"dpu-layers=1"' in raw):
            for flag in ('"dpu-ubwc=2"', '"als=2"'):
                if flag not in raw:
                    continue
                # Remove the token together with one adjacent separator.
                raw = raw.replace(f"{flag}, ", "", 1)
                if flag in raw:
                    raw = raw.replace(f", {flag}", "", 1)
                if flag in raw:
                    raise PatchError(f"board.toml: could not remove {flag} cleanly")
            lines[index] = raw
            hits += 1
    if hits != 1:
        raise PatchError(
            f"board.toml: expected one macOS kernel_args entry with gpu-addon, fingerprint, and dpu-layers, found {hits}"
        )
    return "".join(lines)


def tune_maxvnodes(text: str) -> str:
    """Raise the ADT vnode limit from the 32768 bring-up ceiling to 98304.

    The reference mi6spro v21 notes show the 32768 limit is exhausted once a
    few Electron/browser apps are open, after which vnode reclamation stalls
    the UI.  98304 is the tested value for the same sheng desktop workload.
    """
    old = '"kern.maxvnodes" = 32768'
    new = '"kern.maxvnodes" = 98304'
    if text.count(old) == 1:
        return text.replace(old, new, 1)
    if text.count(new) == 1 and old not in text:
        return text
    raise PatchError(
        f'board.toml: expected one "kern.maxvnodes" = 32768 under [adt.defaults.u32], '
        f'found old={text.count(old)} new={text.count(new)}'
    )


def enable_power_defaults(device_dir: Path) -> None:
    """Enable the mi6spro v21-aligned stability and power switches in built-in args.

    The bootloader command line is already 990 of the 1000 allowed bytes, so
    these switches go into PE_builtin_boot_args next to the other macOS
    defaults.  The boot command line still wins for any explicit override.

    Reference values from meqinxi-hub/mi6spro v21:
      * disp-standby=0: avoid the 120 Hz fence-wait/frame-drop interaction;
      * native-ufs-ah8=0: avoid the UFS auto-hibernate timeout storms;
      * wifi-aspm=0: avoid en0/AWDL retransmission timeouts with ASPM on;
      * platform-sleep-psci=0: keep platform sleep on the non-PSCI deep wait
        path; the unset default is 0x40000004 which the same notes flag as a
        watchdog-reset risk;
      * keep Huanmeng's GPU DCVS HID boost and armcpu-psci-idle=4.
    """
    path = device_dir / "package" / "BootWatchdogPolicy.c"
    if not path.is_file():
        raise PatchError(f"BootWatchdogPolicy.c missing: {path}")
    text = path.read_text()
    anchor = '" gpu-owned-coherent=1 gpu-bundle-system=1'
    if text.count(anchor) != 1:
        raise PatchError(
            f"BootWatchdogPolicy.c: expected one macOS built-in args anchor, found {text.count(anchor)}"
        )
    existing = [
        flag for flag in ("disp-standby=", "armcpu-psci-idle=", "native-ufs-ah8=", "wifi-aspm=", "gpu-dcvs-hid-boost=")
        if flag in text
    ]
    if existing:
        raise PatchError(f"BootWatchdogPolicy.c already contains power arguments: {existing}")
    replacement = (
        '" platform-sleep-psci=0 disp-standby=0 armcpu-psci-idle=4 native-ufs-ah8=0 wifi-aspm=0 '
        'gpu-dcvs-hid-boost=1 gpu-dcvs-boost-ms=1000 '
        'gpu-owned-coherent=1 gpu-bundle-system=1'
    )
    patched = text.replace(anchor, replacement, 1)
    for flag in ("platform-sleep-psci=0", "disp-standby=0", "armcpu-psci-idle=4", "native-ufs-ah8=0",
                 "wifi-aspm=0", "gpu-dcvs-hid-boost=1", "gpu-dcvs-boost-ms=1000", "platform-sleep=1"):
        if flag not in patched:
            raise PatchError(f"BootWatchdogPolicy.c: power flag missing after patch: {flag}")
    path.write_text(patched)
    print(
        "enabled sheng v21-aligned stability/power defaults: platform-sleep-psci=0 disp-standby=0 "
        "armcpu-psci-idle=4 native-ufs-ah8=0 wifi-aspm=0 gpu-dcvs-hid-boost=1 gpu-dcvs-boost-ms=1000",
        flush=True,
    )


def apply_ufs_log_window_guard(device_dir: Path) -> None:
    """UFS-02: check reserve/partition bounds before unsigned subtraction.

    native_ufs_log_open() currently computes partition - reserveBlocks()
    without first proving reserve < partition, and derives an export window
    with first - kExportBlocks without checking it cannot underflow.  On a
    partition smaller than the configured reserve the overlap check wraps
    around and the window can point outside the partition.
    """
    path = device_dir / "drivers" / "ShengUfs" / "NativeUfs.cpp"
    if not path.is_file():
        raise PatchError(f"NativeUfs.cpp missing: {path}")
    text = path.read_text()
    old = """    if (reserveBlocks () < kLogReserveBlocks + kExportBlocks) reason = "reserve too small for the log";
    else if (partition - reserveBlocks () < imageBlocks + 1024) reason = "overlaps the root image";
    else {
      uint64_t first = gStoreGeometry.last + 1 - kLogReserveBlocks;"""
    new = """    const uint64_t reserve = reserveBlocks ();
    const uint64_t guard = imageBlocks + 1024;
    if (reserve < kLogReserveBlocks + kExportBlocks) reason = "reserve too small for the log";
    else if (reserve >= partition) reason = "reserve covers the partition";
    else if (partition - reserve < guard) reason = "overlaps the root image";
    else if (partition < kLogReserveBlocks + kExportBlocks || gStoreGeometry.last + 1 < kExportBlocks) reason = "log window outside the partition";
    else {
      uint64_t first = gStoreGeometry.last + 1 - kLogReserveBlocks;"""
    if text.count(old) != 1:
        raise PatchError(f"UFS-02: expected one log_open block in NativeUfs.cpp, found {text.count(old)}")
    path.write_text(text.replace(old, new, 1))
    print("applied UFS-02 log window underflow guard", flush=True)


def apply_os404_battery_fix(device_dir: Path) -> None:
    """Apply the OS4.0.4.0.XNXCNMX battery-manager property-ID table (+1).

    Upstream issue #259: on HyperOS OS4.0.4.0 the vendor qti_battery_charger
    property IDs shifted by +1 from 0xa5 onward.  With the old IDs the second
    fuel gauge is misread (Gauge2Remaining=0) and the keyboard cover blocks
    USB-C charger detection.  Two OS4.0.4 units verified the +1 mapping and
    the zero-gauge fallback guard from PR #198.

    Only this tablet's installed OS4.0.4.0 needs these IDs; do not apply to
    OS4.0.24/OS1.0.1.0 boards.
    """

    def replace_once(path: Path, old: str, new: str, label: str) -> None:
        if not path.is_file():
            raise PatchError(f"battery source missing: {path}")
        text = path.read_text()
        count = text.count(old)
        if count != 1:
            raise PatchError(f"{label}: expected exactly one match in {path.name}, found {count}")
        path.write_text(text.replace(old, new, 1))

    package = device_dir / "package"
    replace_once(
        package / "ShengBattmgr.h",
        "#define SHENG_BATTMGR_KEYBOARD_PLUGIN 0xe4u",
        "#define SHENG_BATTMGR_KEYBOARD_PLUGIN 0xe5u",
        "OS4.0.4 keyboard plugin property 0xe4 -> 0xe5",
    )
    replace_once(
        package / "ShengChargeAuth.c",
        "SlaveAuthentic = 0xa5,",
        "SlaveAuthentic = 0xa6,",
        "OS4.0.4 SlaveAuthentic 0xa5 -> 0xa6",
    )
    battmgr = package / "ShengBattmgr.c"
    replace_once(
        battmgr,
        "[BmGauge2Remaining] = {SHENG_BATTMGR_OP_BOARD_GET, 0xa6, 0},",
        "[BmGauge2Remaining] = {SHENG_BATTMGR_OP_BOARD_GET, 0xa7, 0},",
        "OS4.0.4 Gauge2Remaining 0xa6 -> 0xa7",
    )
    replace_once(
        battmgr,
        "[BmGauge2Full] = {SHENG_BATTMGR_OP_BOARD_GET, 0xa7, 0},",
        "[BmGauge2Full] = {SHENG_BATTMGR_OP_BOARD_GET, 0xa8, 0},",
        "OS4.0.4 Gauge2Full 0xa7 -> 0xa8",
    )
    replace_once(
        battmgr,
        "[BmSlaveAuthentic] = {SHENG_BATTMGR_OP_BOARD_GET, 0xa5, 1},",
        "[BmSlaveAuthentic] = {SHENG_BATTMGR_OP_BOARD_GET, 0xa6, 1},",
        "OS4.0.4 BmSlaveAuthentic 0xa5 -> 0xa6",
    )
    replace_once(
        battmgr,
        "    const int gauges = HAS(BmGauge1Remaining) && HAS(BmGauge1Full) && HAS(BmGauge2Remaining) && HAS(BmGauge2Full);",
        "    const int gauges = HAS(BmGauge1Remaining) && HAS(BmGauge1Full) && HAS(BmGauge2Remaining) && HAS(BmGauge2Full) &&\n"
        "                       V(BmGauge1Remaining) > 0 && V(BmGauge1Full) > 0 && V(BmGauge2Remaining) > 0 && V(BmGauge2Full) > 0;",
        "zero-gauge fallback guard from PR #198",
    )
    print("applied OS4.0.4 battery property-ID shift (0xe5/0xa6/0xa7/0xa8) and zero-gauge fallback guard", flush=True)


def apply_patch(device_dir: Path, partition_gib: int, data_gib: int | None = None,
                *, output: dict | None = None) -> dict:
    device_dir = device_dir.resolve()
    pin_main_sources(device_dir)
    board_path = device_dir / "board.toml"
    root_layout_path = device_dir / "drivers/ShengUfs/RootLayout.h"
    if not board_path.is_file():
        raise PatchError(f"board.toml not found under {device_dir}")
    if not root_layout_path.is_file():
        raise PatchError(f"ShengUfs RootLayout.h not found at {root_layout_path}")

    try:
        board = tomllib.loads(board_path.read_text())
    except tomllib.TOMLDecodeError as exc:
        raise PatchError(f"cannot parse {board_path}: {exc}") from exc
    userdata = board.get("userdata")
    if not isinstance(userdata, dict):
        raise PatchError("board.toml has no [userdata] section")
    # Fork-specific: this build targets a 12GB/512GB sheng tablet.  Its stock
    # LUN0 userdata is LBA 3094592..128584696 (512GB board.toml still says
    # 3094592..64007162, the 256GB profile).  Force the real stock range so
    # the computed unixnu range matches the GPT written on the device:
    #   280 GiB -> LBA 55184128..128584447 (drops the 9.29 GiB WoA stage/ESP
    #   gap and leaves the final 249 sectors unallocated).
    userdata = dict(userdata)
    userdata["first_lba"] = 3094592
    userdata["last_lba"] = 128584696

    geometry = compute_geometry(userdata, partition_gib)
    if data_gib is None:
        data_gib = partition_gib - ROOT_RESERVE_GIB
    if not isinstance(data_gib, int) or isinstance(data_gib, bool):
        raise PatchError("data_gib must be an integer")
    if data_gib < MIN_DATA_GIB:
        raise PatchError(f"data_gib {data_gib} GiB is too small; need at least {MIN_DATA_GIB} GiB")
    if data_gib > 1024:
        raise PatchError("data_gib exceeds the supported maximum of 1024 GiB")
    if partition_gib - data_gib < ROOT_RESERVE_GIB:
        raise PatchError(
            f"partition {partition_gib} GiB with data_gib {data_gib} GiB leaves "
            f"{partition_gib - data_gib} GiB, less than the {ROOT_RESERVE_GIB} GiB reserve "
            "for root images, logs and headroom"
        )

    board_text = patch_board_text(
        board_path.read_text(),
        geometry["unixnu_first_lba"],
        geometry["unixnu_last_lba"],
        data_gib,
    )
    board_text = enable_macos_gpu_power_args(board_text)
    board_text = enable_dpu_layers_arg(board_text)
    board_text = enable_thermal_monitor_args(board_text)
    board_text = tune_macos_stability_args(board_text)
    board_text = tune_maxvnodes(board_text)
    root_text = patch_root_layout_text(root_layout_path.read_text())

    # Validate the patched TOML before writing either file.
    try:
        patched = tomllib.loads(board_text)
    except tomllib.TOMLDecodeError as exc:
        raise PatchError(f"patched board.toml is invalid: {exc}") from exc
    if int(patched["userdata"]["first_lba"]) != geometry["unixnu_first_lba"]:
        raise PatchError("patched board.toml first_lba validation failed")
    if int(patched["userdata"]["last_lba"]) != geometry["unixnu_last_lba"]:
        raise PatchError("patched board.toml last_lba validation failed")
    value = patched.get("payload", {}).get("runtime", {}).get("data_gib")
    if value is not None and value != data_gib:
        raise PatchError("patched board.toml data_gib validation failed")
    macos = patched.get("os_overrides", {}).get("macos-27.3-26C5035r", {})
    value = macos.get("payload", {}).get("runtime", {}).get("data_gib")
    if value is not None and value != data_gib:
        raise PatchError("patched macOS data_gib validation failed")
    fingerprint = macos.get("payload", {}).get("runtime", {}).get("fingerprint")
    if fingerprint is not True:
        raise PatchError("patched macOS fingerprint runtime is not enabled")
    kernel_args = macos.get("payload", {}).get("kernel_args", [])
    if "gpu-acd=1" not in kernel_args:
        raise PatchError("patched macOS kernel_args is missing gpu-acd=1")
    for flag in ("gpu-ifpc=1", "dpu-ubwc=2", "als=2"):
        if flag in kernel_args:
            raise PatchError(f"patched macOS kernel_args still contains {flag}")
    if "dpu-layers=1" not in kernel_args:
        raise PatchError("patched macOS kernel_args is missing dpu-layers=1")
    for flag in ("thermal=1", "thermal-ms=1000"):
        if flag not in kernel_args:
            raise PatchError(f"patched macOS kernel_args is missing {flag}")
    if len(" ".join(kernel_args)) > 1000:
        raise PatchError("patched macOS kernel_args exceeds the 1000-byte boot argument limit")
    adt_defaults = patched.get("adt", {}).get("defaults", {}).get("u32", {})
    if adt_defaults.get("kern.maxvnodes") != 98304:
        raise PatchError(
            f"patched board.toml kern.maxvnodes is {adt_defaults.get('kern.maxvnodes')!r}, expected 98304"
        )

    # Check GitHub output format early too.
    report = {
        "device_dir": str(device_dir),
        "partition_gib": partition_gib,
        "data_gib": data_gib,
        **geometry,
    }

    root_layout_path.write_text(root_text)
    board_path.write_text(board_text)
    apply_bootreset_patch(device_dir)
    apply_bluetooth_sleep_fix(device_dir)
    apply_os404_battery_fix(device_dir)
    enable_power_defaults(device_dir)
    apply_ufs_log_window_guard(device_dir)
    print("enabled sheng thermal monitor telemetry: thermal=1 thermal-ms=1000", flush=True)

    if output is not None:
        output.append(report)
    return report


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("device", type=Path, help="fresh UniXNU-sheng checkout")
    ap.add_argument("--partition-gib", type=int, required=True, help="new unixnu GPT partition size in GiB")
    ap.add_argument("--data-gib", type=int, default=None,
                    help=f"Data seed size in GiB (default: partition - {ROOT_RESERVE_GIB})")
    ap.add_argument("--report", type=Path, help="write patch report JSON here")
    ap.add_argument("--github-output", type=Path, help="append key=value workflow outputs to this file")
    args = ap.parse_args(argv)

    try:
        report = apply_patch(args.device, args.partition_gib, args.data_gib)
    except (PatchError, OSError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2) + "\n")
    if args.github_output:
        args.github_output.parent.mkdir(parents=True, exist_ok=True)
        with args.github_output.open("a") as out:
            for key in (
                "partition_gib", "data_gib", "unixnu_first_lba", "unixnu_last_lba",
                "unixnu_bytes", "new_userdata_end_lba", "new_userdata_bytes",
            ):
                out.write(f"{key}={report[key]}\n")
    print(
        f"patched {report['device_dir']}: unixnu LBA "
        f"{report['unixnu_first_lba']}..{report['unixnu_last_lba']} "
        f"({report['partition_gib']} GiB), data_gib={report['data_gib']}, "
        f"remaining userdata {report['new_userdata_bytes'] / GIB:.3f} GiB"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
