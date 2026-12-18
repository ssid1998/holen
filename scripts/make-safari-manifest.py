#!/usr/bin/env python3
"""Build the Safari variant of the Holen web extension manifest.

Safari Web Extensions reject the Chromium-only "key" field and do not
support ES-module background service workers, so the Safari appex ships
the same manifest without "key" and with a classic (non-module) service
worker. background.js uses no imports or exports, so it runs unchanged.

Usage: make-safari-manifest.py SOURCE.json OUTPUT.json VERSION
"""

import json
import sys


def main():
    if len(sys.argv) != 4:
        print("usage: make-safari-manifest.py SOURCE OUTPUT VERSION", file=sys.stderr)
        return 2
    source, output, version = sys.argv[1], sys.argv[2], sys.argv[3]
    with open(source, encoding="utf-8") as handle:
        manifest = json.load(handle)
    manifest.pop("key", None)
    background = manifest.get("background")
    if isinstance(background, dict):
        background.pop("type", None)
    manifest["version"] = version
    with open(output, "w", encoding="utf-8") as handle:
        json.dump(manifest, handle, indent=2)
        handle.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
