#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Assemble the local Icon Composer design from a user-supplied SVG wordmark."""

import json
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def prepare_icon(source: Path, package: Path) -> None:
    svg = "http://www.w3.org/2000/svg"
    original = ET.parse(source).getroot()
    if original.tag != f"{{{svg}}}svg" or original.get("viewBox") != "0 0 1200 600":
        raise ValueError("expected the VRChat Logo Black SVG from the Press Kit")

    canvas = {"width": "1024", "height": "1024", "viewBox": "0 0 1024 1024"}
    foreground = ET.Element("svg", {"xmlns": svg, **canvas})
    mark = ET.SubElement(foreground, "g", {
        "transform": "translate(512 512) scale(1.2427184466) translate(-512 -512) "
                     "translate(108.474 338.638) scale(0.673)",
    })
    for element in original:
        kind = element.tag.removeprefix(f"{{{svg}}}")
        if kind == "defs":
            continue
        if kind not in ("path", "polygon") or element.get("class") not in (None, "cls-1"):
            raise ValueError("unsupported artwork in VRChat Logo Black.svg")
        geometry = "d" if kind == "path" else "points"
        ET.SubElement(mark, kind, {
            geometry: element.attrib[geometry],
            "fill": "#ffffff" if element.get("class") == "cls-1" else "#000000",
        })
    if not len(mark):
        raise ValueError("the wordmark SVG is empty")

    assets = package / "Assets"
    assets.mkdir(parents=True)
    ET.ElementTree(foreground).write(assets / "Wordmark.svg", encoding="utf-8")
    (assets / "Background.svg").write_text(f'''<svg xmlns="{svg}" width="1024" height="1024" viewBox="0 0 1024 1024">
  <defs>
    <linearGradient id="blue" gradientUnits="userSpaceOnUse" x1="381.401" y1="24.599"
                    x2="642.599" y2="999.401" color-interpolation="sRGB">
      <stop offset="0" stop-color="#115ec4"/>
      <stop offset=".5" stop-color="#075192"/>
      <stop offset="1" stop-color="#003980"/>
    </linearGradient>
  </defs>
  <rect width="1024" height="1024" fill="url(#blue)"/>
</svg>
''', encoding="utf-8")

    # Icon Composer stores the foreground first and masks the square canvas at display time.
    icon = {
        "fill-specializations": [{"value": {"solid": "srgb:0.027451,0.317647,0.572549,1.000000"}}],
        "groups": [
            {
                "name": "VRChat wordmark",
                "layers": [{"name": "VRChat wordmark", "glass": True, "image-name": "Wordmark.svg"}],
                "shadow": {"kind": "neutral", "opacity": 0.12},
                "translucency": {"enabled": False, "value": 0.5},
            },
            {
                "name": "Blue background",
                "layers": [{"name": "Blue background", "glass": False, "image-name": "Background.svg"}],
                "shadow": {"kind": "neutral", "opacity": 0},
                "specular": False,
                "translucency": {"enabled": False, "value": 0.5},
            },
        ],
        "supported-platforms": {"squares": "shared"},
    }
    (package / "icon.json").write_text(json.dumps(icon, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("Usage: prepare-app-icon.py wordmark.svg output.icon")
    try:
        prepare_icon(Path(sys.argv[1]), Path(sys.argv[2]))
    except (OSError, ET.ParseError, ValueError, KeyError) as error:
        sys.exit(f"Could not prepare the app icon: {error}")
