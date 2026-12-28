#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Checks the website in site/ (ADR-0027, ADR-0065), here and in .github/workflows/pages.yml.

    scripts/check-site.py            local files, anchors and the guide's list of pages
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
            self.in_contents = attributes.get("id") == "contents"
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

# The guide's list has every page once, and the pages follow each other in its order.
guide = SITE / "guide.html"
listed = [(SITE / link).resolve() for link in pages[guide].contents]
topics = [path for path in pages if path.parent == SITE / "guide"]
if sorted(listed) != topics:
    problem(guide, "the table of contents does not list each page in guide/ once")
for index, path in enumerate(listed):
    if path not in pages:
        continue
    expected = {}
    if index:
        expected["prev"] = listed[index - 1].name
    if index + 1 < len(listed):
        expected["next"] = listed[index + 1].name
    if pages[path].pager != expected:
        problem(path, f"previous and next are {pages[path].pager}, not {expected}")

# The single page that the guide was before: guide.html sends its anchors to the new pages.
moved = re.findall(r'"([a-z-]+)": "([a-z-]+\.html)(?:#([a-z-]+))?"', guide.read_text(encoding="utf-8"))
if not moved:
    problem(guide, "the list of moved anchors is gone")
for anchor, name, fragment in moved:
    target = pages.get(SITE / "guide" / name)
    if anchor not in pages[guide].ids or not target or (fragment and fragment not in target.ids):
        problem(guide, f"the moved anchor {anchor} leads nowhere")

if "--online" in sys.argv[1:]:
    # A new file is there once the first release with it is published.
    files = {link: path for path, page in pages.items() for link in page.links if "/releases/latest/download/" in link}
    for url, path in files.items():
        if subprocess.run(["curl", "-fsSIL", "--retry", "3", "-o", "/dev/null", url]).returncode:
            problem(path, f"the latest release does not have {url}")

print(f"{len(pages)} pages, {len(problems)} problems")
sys.exit(bool(problems))
