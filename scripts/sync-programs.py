#!/usr/bin/env python3
"""Mirror herdr-app's program table and icons into Kelpie.

    nix shell nixpkgs#librsvg -c python3 -I scripts/sync-programs.py ~/github/herdr-app

Reads herdr-app's defaults/programs.json and defaults/icons/, then writes
Sources/HerdrKit/ProgramTable.swift (the table) and one imageset per icon under
App/Resources/Assets.xcassets/Programs/. Run it again when herdr-app's table changes.

Icons whose licence herdr-app's icons/LICENSES.md doesn't cover (UNCLEAR below) are left
out: the phone draws the program's initial on its tile instead. The rest come from
Simple Icons (CC0), Lucide (ISC/MIT) and LobeHub icons (MIT), plus pi.svg, checked by hand
against its own upstream (below); see NOTICE.
"""
import json
import os
import re
import shutil
import subprocess
import sys

# Not from Simple Icons, Lucide or LobeHub, and with no licence of their own in herdr-app.
# (pi.svg isn't here: it is a one-colour redraw of pi's own 4x4 mark, PiLogo.tsx in
# github.com/earendil-works/pi, MIT; App/Resources/Licenses/LICENSE-pi.txt.)
# crush.svg is Charm's own mark (role="img" like Simple Icons, but not one of theirs), and
# herdr-app's icons/LICENSES.md records no licence for it.
UNCLEAR = {"pig", "kiro", "mastracode", "prime-agent", "crush"}

# SVG features CoreSVG (asset catalogs) doesn't draw, or draws wrongly: antigravity.svg's
# blurred gradients come out as hard-edged blobs. Icons using any of them are rasterised
# with librsvg (`rsvg-convert`; `nix shell nixpkgs#librsvg`) into 1x/2x/3x PNGs instead.
RASTERISE = re.compile(r"<(filter|mask|foreignObject|text|image|pattern)[\s>/]")
RASTER_POINTS = 32  # comfortably above the largest tile glyph (ProgramTile)

def write_png(svg_path, folder, stem):
    images = []
    for scale in (1, 2, 3):
        name = f"{stem}@{scale}x.png"
        px = str(RASTER_POINTS * scale)
        try:
            subprocess.run(["rsvg-convert", "-w", px, "-h", px, "-o", os.path.join(folder, name), svg_path], check=True)
        except FileNotFoundError:
            sys.exit(f"{stem}.svg needs rasterising: run under `nix shell nixpkgs#librsvg`")
        images.append({"filename": name, "idiom": "universal", "scale": f"{scale}x"})
    return images

def swift_string(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'

def swift_list(items):
    return "[" + ", ".join(swift_string(i) for i in items) + "]"

def clean_svg(text):
    """What CoreSVG (asset catalogs) needs: no `1em` sizes or CSS on the root, no currentColor."""
    text = re.sub(r'\s(width|height)="1em"', "", text)
    text = re.sub(r'\sstyle="[^"]*"', "", text)
    text = re.sub(r'\sclass="[^"]*"', "", text)
    return text.replace("currentColor", "#000000")

def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    app = os.path.abspath(os.path.expanduser(sys.argv[1]))
    here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    table = json.load(open(os.path.join(app, "defaults", "programs.json")))
    try:
        rev = subprocess.run(["git", "-C", app, "rev-parse", "--short", "HEAD"], capture_output=True, text=True).stdout.strip()
    except OSError:
        rev = ""

    assets = os.path.join(here, "App", "Resources", "Assets.xcassets", "Programs")
    if os.path.isdir(assets):
        shutil.rmtree(assets)
    os.makedirs(assets)
    with open(os.path.join(assets, "Contents.json"), "w") as f:
        json.dump({"info": {"author": "xcode", "version": 1}, "properties": {"provides-namespace": True}}, f, indent=2)
        f.write("\n")

    rows = []
    for key in sorted(table["programs"]):
        e = table["programs"][key]
        tint = e.get("tint", True)
        icon = None
        if e.get("icon"):
            stem = os.path.splitext(os.path.basename(e["icon"]))[0]
            if stem not in UNCLEAR:
                icon = stem
                source = os.path.join(app, "defaults", e["icon"])
                svg = clean_svg(open(source).read())
                folder = os.path.join(assets, stem + ".imageset")
                os.makedirs(folder, exist_ok=True)
                properties = {}
                if RASTERISE.search(svg):
                    images = write_png(source, folder, stem)
                else:
                    with open(os.path.join(folder, stem + ".svg"), "w") as f:
                        f.write(svg)
                    images = [{"filename": stem + ".svg", "idiom": "universal"}]
                    properties["preserves-vector-representation"] = True
                properties["template-rendering-intent"] = "template" if tint else "original"
                contents = {
                    "images": images,
                    "info": {"author": "xcode", "version": 1},
                    "properties": properties,
                }
                with open(os.path.join(folder, "Contents.json"), "w") as f:
                    json.dump(contents, f, indent=2)
                    f.write("\n")
        rows.append(
            "        Entry(key: {}, name: {}, icon: {}, tint: {}, tile: {}, color: {}, match: {}, run: {}),".format(
                swift_string(key),
                swift_string(e.get("name", key)),
                swift_string(icon) if icon else "nil",
                "true" if tint else "false",
                swift_string(e.get("tile", "#1c1d21")),
                swift_string(e.get("color", "#ffffff")),
                swift_list(e.get("match", [])),
                swift_list(e.get("run", [])),
            )
        )

    out = [
        "// Generated by scripts/sync-programs.py from herdr-app's defaults/programs.json"
        + (f" ({rev})" if rev else "") + ".",
        "// Don't edit by hand: change herdr-app's table and run the script again.",
        "",
        "extension Programs {",
        "    /// Shells: a terminal running one of these runs no program of its own.",
        "    static let shells: [String] = " + swift_list(table.get("shells", [])),
        "    /// Runners whose arguments name the program (`node vite.js`, `npx vitest`, `uv run pytest`).",
        "    static let interpreters: [String] = " + swift_list(table.get("interpreters", [])),
        "",
        "    /// Every built-in entry, by key (the order the desktop searches them in).",
        "    public static let table: [Entry] = [",
        *rows,
        "    ]",
        "}",
        "",
    ]
    with open(os.path.join(here, "Sources", "HerdrKit", "ProgramTable.swift"), "w") as f:
        f.write("\n".join(out))

main()
