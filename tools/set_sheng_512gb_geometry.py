#!/usr/bin/env python3
"""Set the stock LUN0 userdata geometry for this 512GB sheng tablet.

The upstream board.toml carries the 256GB profile (userdata ending at LBA
64007162).  This tablet's stock userdata runs from LBA 3094592 to 128584696
(the WoA dual-boot installer split 280 GiB + 9 GiB + 300 MiB from its tail).
Applying this before patch_unixnu_sheng.py makes the patch script compute the
exact 280 GiB unixnu partition used by the GPT we write with TWRP:
  LBA 55184128..128584447  (280 GiB, 1 MiB aligned end)
"""
from __future__ import annotations

import re
import sys
import tomllib
from pathlib import Path

FIRST_LBA = 3094592
LAST_LBA = 128584696


def main() -> int:
    if len(sys.argv) != 2:
        raise SystemExit(f"usage: {sys.argv[0]} <board.toml>")
    path = Path(sys.argv[1])
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    section = None
    replaced = {"first_lba": 0, "last_lba": 0}
    out: list[str] = []
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            section = stripped[1:-1].strip().strip('"')
            out.append(line)
            continue
        if section == "userdata":
            for key, value in (("first_lba", FIRST_LBA), ("last_lba", LAST_LBA)):
                match = re.match(
                    rf'^(\s*)"?{key}"?\s*=\s*\d+(.*)$', line.rstrip("\n")
                )
                if match:
                    line = f'{match.group(1)}"{key}" = {value}{match.group(2)}\n'
                    replaced[key] += 1
        out.append(line)
    if replaced != {"first_lba": 1, "last_lba": 1}:
        raise SystemExit(f"unexpected replacement count in [userdata]: {replaced}")
    text = "".join(out)
    board = tomllib.loads(text)
    userdata = board.get("userdata", {})
    if userdata.get("first_lba") != FIRST_LBA or userdata.get("last_lba") != LAST_LBA:
        raise SystemExit(f"geometry validation failed: {userdata}")
    path.write_text(text, encoding="utf-8")
    print(f"Set 512GB sheng userdata geometry: first_lba={FIRST_LBA} last_lba={LAST_LBA}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
