#!/usr/bin/env python3
# python scripts/build_wheels.py [--only linux-x86_64,...]
# cross-compiles libniio and builds ~0.7 MB wheels into dist/ (needs uv or pip; $NIIO_ZIG picks the zig)
import os
import sys
import shutil
import argparse
import subprocess
import importlib.util
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# name -> (zig target, wheel platform tag)
TARGETS = {
    "linux-x86_64": ("x86_64-linux-gnu.2.17", "manylinux_2_17_x86_64.manylinux2014_x86_64"),
    "linux-aarch64": ("aarch64-linux-gnu.2.17", "manylinux_2_17_aarch64.manylinux2014_aarch64"),
    "macos-x86_64": ("x86_64-macos.11.0", "macosx_11_0_x86_64"),
    "macos-arm64": ("aarch64-macos.11.0", "macosx_11_0_arm64"),
    "windows-x86_64": ("x86_64-windows-gnu", "win_amd64"),
}


def frontend(out):
    if uv := shutil.which("uv"):  # uv or pip, both fetch hatchling
        return [uv, "build", "--wheel", "-o", str(out), str(ROOT)]
    if importlib.util.find_spec("pip"):
        return [sys.executable, "-m", "pip", "wheel", "--no-deps", "-w", str(out), str(ROOT)]
    raise SystemExit("needs uv or pip")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="", help="comma-separated subset of: " + ", ".join(TARGETS))
    a = ap.parse_args()
    names = [n for n in a.only.split(",") if n] or list(TARGETS)
    out = ROOT / "dist"
    out.mkdir(exist_ok=True)
    for n in names:
        target, plat = TARGETS[n]
        print(f"== {n} ({target})", flush=True)
        env = os.environ | {"NIIO_ZIG_TARGET": target, "NIIO_WHEEL_PLAT": plat}
        subprocess.run(frontend(out), env=env, check=True, stdout=subprocess.DEVNULL)
        for whl in out.glob(f"niio-*-py3-none-{plat}.whl"):
            print(f"   {whl.name}  ({whl.stat().st_size // 1024} KB)")


if __name__ == "__main__":
    main()
