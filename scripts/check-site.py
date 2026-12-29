#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Checks the website in site/ (ADR-0027, ADR-0065), here and in .github/workflows/pages.yml.

    scripts/check-site.py            local files, anchors and the order of the guide's pages
    scripts/check-site.py --online   also that the latest release has the files that pages link to
"""
import re
import subprocess
import sys
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

SITE = Path(__file__).resolve().parent.parent / "site"
REPOSITORY = "https://github.com/yuitof/vrchat-for-mac"


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.ids, self.links, self.contents, self.pager = [], [], [], {}
        self.in_contents = 0
        self.feed(path.read_text(encoding="utf-8"))

    def handle_starttag(self, tag, attributes):
        attributes = dict(attributes)
        if "id" in attributes:
            self.ids.append(attributes["id"])
        if tag == "nav":
            self.in_contents = attributes.get("class") == "guide-tabs"
        for name in ("href", "src"):
            if attributes.get(name):
                self.links.append(attributes[name])
        if tag == "a" and self.in_contents:
            self.contents.append(attributes["href"])
        if tag == "a" and attributes.get("rel") in ("prev", "next"):
            self.pager[attributes["rel"]] = attributes["href"]

    def handle_endtag(self, tag):
        if tag == "nav":
            self.in_contents = 0


problems = []
pages = {path: Page(path) for path in sorted(SITE.rglob("*.html"))}


def problem(path, text):
    problems.append(text)
    print(f"::error file={path.relative_to(SITE.parent)}::{text}")


for path, page in pages.items():
    for name in {name for name in page.ids if page.ids.count(name) > 1}:
        problem(path, f"id {name} is used more than once")
    for link in page.links:
        url = urlsplit(link)
        if url.scheme or url.netloc:
            # What the docs explain is on the website too.
            if re.match(re.escape(REPOSITORY) + r"(/(blob|tree)/|#)", link):
                problem(path, f"{link} is a document on GitHub; show it on the website")
            continue
        target = (path.parent / unquote(url.path)).resolve() if url.path else path
        if not target.is_file():
            problem(path, f"missing {link}")
        elif url.fragment and target in pages and url.fragment not in pages[target].ids:
            problem(path, f"no such anchor: {link}")

# Each page of the guide lists all of them at the top, in the same order, and the pager follows it.
guide = SITE / "guide.html"
listed = [(SITE / link).resolve() for link in pages[guide].contents]
if sorted(listed) != sorted([guide] + [path for path in pages if path.parent == SITE / "guide"]):
    problem(guide, "the links at the top do not have each page of the guide once")
for index, path in enumerate(listed):
    if path not in pages:
        continue
    if [(path.parent / link).resolve() for link in pages[path].contents] != listed:
        problem(path, "the links at the top differ from those in guide.html")
    neighbors = {"prev": index - 1, "next": index + 1}
    expected = {name: listed[at] for name, at in neighbors.items() if 0 <= at < len(listed)}
    if {name: (path.parent / link).resolve() for name, link in pages[path].pager.items()} != expected:
        problem(path, "the previous and next links do not follow the order at the top")

# Released installers and release notes link to these anchors of the guide's first version.
moved = dict(re.findall(r'"([a-z-]+)": "([^"]+)"', guide.read_text(encoding="utf-8")))
for anchor in ("check", "install", "open-anyway", "terminal", "first-launch", "accessibility", "sign-in", "play",
               "trouble", "remove"):
    page, _, fragment = moved.get(anchor, f"#{anchor}").partition("#")
    target = pages.get(SITE / page if page else guide)
    if not target or (fragment and fragment not in target.ids):
        problem(guide, f"the earlier anchor {anchor} leads nowhere")

if "--online" in sys.argv[1:]:
    # A new file is there once the first release with it is published.
    files = {link: path for path, page in pages.items() for link in page.links if "/releases/latest/download/" in link}
    for url, path in files.items():
        if subprocess.run(["curl", "-fsSIL", "--retry", "3", "-o", "/dev/null", url]).returncode:
            problem(path, f"the latest release does not have {url}")

print(f"{len(pages)} pages, {len(problems)} problems")
sys.exit(bool(problems))
