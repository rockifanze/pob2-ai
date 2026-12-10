"""Regenerate PoB's passive-tree data straight from the installed PoE2 client.

    python scripts/treegen.py                    # find the client, write work/treedata/<ver>/
    python scripts/treegen.py --client "D:/Games/Path of Exile 2"
    python scripts/treegen.py --install          # also copy into vendor PoB TreeData

Runs PoB's own exporter (src/Export/Scripts/passivetree.lua) headless through
treegen/export_tree.lua, then compares the result with the tree PoB ships.
Needs tools/ooz/bun_extract_file.exe (zao/ooz release) and tools/luajit-pob.
"""
from __future__ import annotations

import argparse
import difflib
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
POB = ROOT / "vendor" / "PathOfBuilding-PoE2"
EXPORT_DIR = POB / "src" / "Export"
LUAJIT = ROOT / "tools" / "luajit-pob" / "luajit.exe"
OOZ = ROOT / "tools" / "ooz"
# Same layout PoB maintainers use: extraction goes to src/Export/ggpk/, which
# PoB's .gitignore already ignores. Export scripts (enums.lua) assume cwd == work dir.
WORK = EXPORT_DIR


def find_client() -> Path:
    """Standalone install (registry) first, then the default Steam location."""
    candidates: list[Path] = []
    try:
        import winreg
        for name in ("Path of Exile 2",):
            try:
                with winreg.OpenKey(winreg.HKEY_CURRENT_USER, rf"Software\GrindingGearGames\{name}") as k:
                    candidates.append(Path(winreg.QueryValueEx(k, "InstallLocation")[0]))
            except OSError:
                pass
    except ImportError:
        pass
    candidates.append(Path(r"C:\Program Files (x86)\Steam\steamapps\common\Path of Exile 2"))
    for c in candidates:
        if (c / "Content.ggpk").exists():
            return c / "Content.ggpk"
        if (c / "Bundles2").exists():  # Steam layout: pass the directory
            return c
    sys.exit("PoE2 client not found; pass --client")


def latest_pob_version() -> str:
    versions = sorted(p.name for p in (POB / "src" / "TreeData").iterdir()
                      if p.is_dir() and p.name[0].isdigit())
    return versions[-1]


def compare(new: Path, old: Path) -> None:
    if not old.exists():
        print(f"no shipped tree at {old}; nothing to compare")
        return
    a = old.read_text(encoding="utf-8", errors="replace").splitlines()
    b = new.read_text(encoding="utf-8", errors="replace").splitlines()
    if a == b:
        print(f"identical to the tree PoB ships ({old.relative_to(ROOT)})")
        return
    diff = list(difflib.unified_diff(a, b, "pob", "client", n=0, lineterm=""))
    changed = sum(1 for d in diff if d[:1] in "+-" and d[:3] not in ("+++", "---"))
    print(f"differs from the shipped tree: {changed} changed lines; first ones:")
    for line in diff[:40]:
        print("  " + line[:160])


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--client", help="Content.ggpk, or the Steam game directory")
    ap.add_argument("--version", help="tree version label (default: newest PoB TreeData)")
    ap.add_argument("--assets", action="store_true", help="rebuild sprites (needs nvtt_export + GIMP)")
    ap.add_argument("--install", action="store_true", help="copy result into the vendored PoB")
    args = ap.parse_args()

    client = Path(args.client) if args.client else find_client()
    if client.is_dir() and (client / "Content.ggpk").exists():
        client = client / "Content.ggpk"
    version = args.version or latest_pob_version()
    out = ROOT / "work" / "treedata"
    for exe in (LUAJIT, OOZ / "bun_extract_file.exe"):
        if not exe.exists():
            sys.exit(f"missing {exe}; see README (setup)")

    ggpk_dir = WORK / "ggpk"
    ggpk_dir.mkdir(parents=True, exist_ok=True)
    (out / version).mkdir(parents=True, exist_ok=True)
    for f in OOZ.iterdir():
        if f.suffix.lower() in (".exe", ".dll"):
            shutil.copy2(f, ggpk_dir / f.name)

    env = dict(os.environ)
    env["LUA_PATH"] = f"{POB / 'runtime' / 'lua'}/?.lua;{POB / 'runtime' / 'lua'}/?/init.lua;;"
    env["LUA_CPATH"] = f"{LUAJIT.parent}/?.dll;;"
    # The exporter runs `cd ggpk && bun_extract_file.exe`; with this variable set,
    # cmd does not look in the current directory for the exe.
    # (os.environ upper-cases keys on Windows, so match case-insensitively.)
    for key in [k for k in env if k.upper() == "NODEFAULTCURRENTDIRECTORYINEXEPATH"]:
        del env[key]
    print(f"client : {client}\nversion: {version}\noutput : {out / version}")
    t = time.time()
    subprocess.run(
        [str(LUAJIT), str(ROOT / "treegen" / "export_tree.lua"),
         str(WORK), str(client), str(out), version, "assets" if args.assets else ""],
        cwd=EXPORT_DIR, env=env, check=True)
    print(f"export took {time.time() - t:.1f}s")

    compare(out / version / "tree.lua", POB / "src" / "TreeData" / version / "tree.lua")

    if args.install:
        dest = POB / "src" / "TreeData" / version
        for name in ("tree.lua", "tree.json"):
            if (out / version / name).exists():
                shutil.copy2(out / version / name, dest / name)
        print(f"installed into {dest}")


if __name__ == "__main__":
    main()
