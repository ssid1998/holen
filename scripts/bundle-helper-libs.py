#!/usr/bin/env python3
"""Bundle non-system dynamic libraries for Contents/Helpers/holen-torrentd.

Copies every Homebrew/local library the helper (transitively) links into
Contents/Frameworks and rewrites install names to @loader_path-relative
paths so the shipped app never depends on the build machine's Homebrew.
Usage: bundle-helper-libs.py <App.app>
"""
import os
import shutil
import subprocess
import sys

LOCAL_PREFIXES = ("/opt/homebrew/", "/usr/local/", "/Users/")


def linked_libraries(path):
    out = subprocess.run(["otool", "-L", path], capture_output=True, text=True, check=True).stdout
    libs = []
    for line in out.splitlines()[1:]:
        token = line.strip().split(" ")[0]
        if token:
            libs.append(token)
    return libs


def run(cmd):
    subprocess.run(cmd, check=True, capture_output=True, text=True)


def main():
    if len(sys.argv) != 2:
        print("usage: bundle-helper-libs.py <App.app>", file=sys.stderr)
        return 2
    app = sys.argv[1]
    helper = os.path.join(app, "Contents", "Helpers", "holen-torrentd")
    frameworks = os.path.join(app, "Contents", "Frameworks")
    if not os.path.isfile(helper):
        return 0
    os.makedirs(frameworks, exist_ok=True)

    queue = [helper]
    seen_files = set()
    bundled = []
    while queue:
        current = queue.pop(0)
        if current in seen_files:
            continue
        seen_files.add(current)
        in_frameworks = os.path.dirname(os.path.abspath(current)) == os.path.abspath(frameworks)
        for dep in linked_libraries(current):
            if not dep.startswith(LOCAL_PREFIXES):
                continue
            base = os.path.basename(dep)
            target = os.path.join(frameworks, base)
            if not os.path.exists(target):
                shutil.copyfile(os.path.realpath(dep), target)
                bundled.append(base)
                queue.append(target)
            new_ref = ("@loader_path/" + base) if in_frameworks else ("@loader_path/../Frameworks/" + base)
            run(["install_name_tool", "-change", dep, new_ref, current])
        if in_frameworks:
            run(["install_name_tool", "-id", "@loader_path/" + os.path.basename(current), current])

    if bundled:
        print("Bundled helper libraries: " + ", ".join(sorted(set(bundled))))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
