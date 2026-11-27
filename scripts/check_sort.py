#!/usr/bin/env python3
"""End-to-end check of the Processes view, headless.

Runs the real GTK app under Xvfb with ISYTASK_SORTTEST=1: it clicks the
column headers like a user would and prints the top rows after each click.
This script then checks, for every printed row and block:

  1. the value the view sorts by equals the text it paints
     (a double sent through C varargs from Zig once arrived as garbage:
     the text said 15.6 % while the sort key was 1e-300);
  2. rows are ordered by the column and direction the model reports;
  3. the run reached SORTTEST DONE.

usage: scripts/check_sort.py [path/to/isytask]   (default zig-out/bin/isytask)
"""
import os
import re
import shutil
import subprocess
import sys

BIN = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/isytask"
HEAD = re.compile(r"^== after click (.*): sort_id=(-?\d+) order=(asc|desc)$")
ROW = re.compile(r"^   pid=(\d+) cpu=([\d.]+) txt=(\S+) % mem=(\d+) (.*)$")
KEY = {3: ("cpu", float), 5: ("mem", int), 2: ("pid", int)}  # 0 = name, not numeric


def run() -> str:
    env = dict(os.environ, ISYTASK_SORTTEST="1", GDK_BACKEND="x11")
    # no session bus: the app must not hand off to an instance already running
    env["DBUS_SESSION_BUS_ADDRESS"] = "disabled:"
    cmd = [BIN]
    if "ISYTASK_DISPLAY" in os.environ:
        env["DISPLAY"] = os.environ["ISYTASK_DISPLAY"]
    else:
        if not shutil.which("xvfb-run"):
            sys.exit("xvfb-run not found (apt install xvfb)")
        cmd = ["xvfb-run", "-a", "-s", "-screen 0 1280x800x24", BIN]
    p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    out = p.stdout + p.stderr
    if p.returncode != 0:
        print(out)
        sys.exit(f"isytask exited {p.returncode}")
    return out


def main() -> None:
    out = run()
    blocks, cur = [], None
    for line in out.splitlines():
        if m := HEAD.match(line):
            cur = {"label": m[1], "id": int(m[2]), "order": m[3], "sections": [[]]}
            blocks.append(cur)
        elif line == "   --" and cur:
            cur["sections"].append([])
        elif (m := ROW.match(line)) and cur:
            cur["sections"][-1].append(
                {"pid": int(m[1]), "cpu": float(m[2]), "txt": m[3], "mem": int(m[4]), "name": m[5]}
            )

    fails = []
    if "SORTTEST DONE" not in out:
        fails.append("run did not reach SORTTEST DONE")
    if len(blocks) < 5:
        fails.append(f"expected 5 dumps, got {len(blocks)}")
    rows = 0
    for b in blocks:
        for sec in b["sections"]:
            for r in sec:
                rows += 1
                painted = float(r["txt"].replace(",", "."))
                if abs(painted - r["cpu"]) > 0.051:
                    fails.append(f"[{b['label']}] {r['name']}: sort key cpu={r['cpu']} but painted {r['txt']} %")
            if b["id"] in KEY and len(sec) > 1:
                field, _ = KEY[b["id"]]
                vals = [r[field] for r in sec]
                ok = vals == sorted(vals, reverse=(b["order"] == "desc"))
                if not ok:
                    fails.append(f"[{b['label']}] {field} not {b['order']}: {vals}")
    labels = [(b["label"], b["id"], b["order"]) for b in blocks]
    print(f"dumps: {labels}")
    print(f"rows checked: {rows}")
    # first click on a numeric column must sort biggest-first, like Windows
    mem = [b for b in blocks if b["label"] == "Memoria"]
    if mem and mem[0]["order"] != "desc":
        fails.append("first click on Memoria did not sort descending")
    if rows == 0:
        fails.append("no rows parsed")
    if fails:
        print("FAIL")
        for f in fails:
            print("  -", f)
        sys.exit(1)
    print("PASS")


if __name__ == "__main__":
    main()
