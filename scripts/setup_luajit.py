"""Build tools/luajit-pob: a stock luajit.exe host running PoB's patched lua51.dll.

PoB ships a LuaJIT fork (runtime/lua51.dll) that adds compound assignment
(`x += 1`), which PoB's Lua sources use. Stock LuaJIT cannot parse them, and
PoB ships no console host. We copy a stock luajit.exe (winget DEVCOM.LuaJIT),
then rename the single version-check import (`luaJIT_version_2_1_<N>`) to the
one PoB's DLL exports. The names are the same length, so the patch is
in place. Everything else the host imports is the plain Lua C API.

Usage: python scripts/setup_luajit.py [path/to/luajit.exe]
"""
import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUNTIME = ROOT / "vendor" / "PathOfBuilding-PoE2" / "runtime"
OUT = ROOT / "tools" / "luajit-pob"
DEFAULT_HOST = Path.home() / "AppData/Local/Programs/LuaJIT/bin/luajit.exe"
DLLS = ["lua51.dll", "lua-utf8.dll", "lzip.dll", "socket.dll", "z.dll", "zlib1.dll",
        "zstd.dll", "concrt140.dll", "vcruntime140.dll", "vcruntime140_1.dll",
        "msvcp140.dll", "msvcp140_1.dll", "msvcp140_2.dll",
        "msvcp140_atomic_wait.dll", "msvcp140_codecvt_ids.dll"]
VER = re.compile(rb"luaJIT_version_2_1_\d+")


def main() -> None:
    if len(sys.argv) > 1:
        host = Path(sys.argv[1])
    elif DEFAULT_HOST.exists():
        host = DEFAULT_HOST
    else:
        found = shutil.which("luajit")
        host = Path(found) if found else DEFAULT_HOST
    if not host.exists():
        sys.exit(f"luajit.exe not found at {host}; run: winget install DEVCOM.LuaJIT")
    OUT.mkdir(parents=True, exist_ok=True)
    for dll in DLLS:
        src = RUNTIME / dll
        if src.exists():
            shutil.copy2(src, OUT / dll)

    want = VER.search((RUNTIME / "lua51.dll").read_bytes())
    exe = bytearray(host.read_bytes())
    have = VER.search(exe)
    if not (want and have):
        sys.exit("could not find the luaJIT_version symbol in host or DLL")
    if len(want.group()) != len(have.group()):
        sys.exit(f"symbol length differs: {have.group()} vs {want.group()}")
    old = bytes(have.group())  # copy before patching; the match views `exe`
    exe[have.start():have.end()] = want.group()
    (OUT / "luajit.exe").write_bytes(exe)
    print(f"{old.decode()} -> {want.group().decode()}; wrote {OUT / 'luajit.exe'}")


if __name__ == "__main__":
    main()
