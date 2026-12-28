// SPDX-License-Identifier: MIT
// The guide's table of contents and search. Both read the pages themselves: guide.html has the
// only list of the pages, so there is nothing to build. Without script, the Table of Contents
// links go to that list.
(() => {
  "use strict";

  const bar = document.querySelector(".guide-bar");
  const home = new URL(document.querySelector('.nav-links a[href$="guide.html"]').href);
  const isHome = Boolean(document.getElementById("contents"));

  const load = async (url) => {
    const response = await fetch(url);
    if (!response.ok) throw new Error(`${url}: ${response.status}`);
    return new DOMParser().parseFromString(await response.text(), "text/html");
  };

  // Links in another page are relative to it.
  let contents;
  const getContents = () => {
    contents ??= (async () => {
      const list = (isHome ? document : await load(home)).getElementById("contents").cloneNode(true);
      for (const element of [list, ...list.querySelectorAll("[id]")]) element.removeAttribute("id");
      list.removeAttribute("aria-labelledby");
      for (const link of list.querySelectorAll("a")) {
        link.href = new URL(link.getAttribute("href"), home).href;
        if (new URL(link.href).pathname === location.pathname) link.setAttribute("aria-current", "page");
      }
      return list;
    })();
    contents.catch(() => { contents = undefined; });
    return contents;
  };

  // ---------- Table of contents ----------

  const contentsLink = document.querySelector(".guide-bar .contents-link");
  if (contentsLink && window.HTMLDialogElement) {
    let dialog;
    contentsLink.addEventListener("click", async (event) => {
      if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      try {
        if (!dialog) {
          const list = await getContents();
          if (dialog) return;
          dialog = document.createElement("dialog");
          dialog.className = "contents-dialog";
          dialog.setAttribute("aria-label", "Table of Contents");
          const close = document.createElement("button");
          close.type = "button";
          close.className = "contents-close";
          close.setAttribute("aria-label", "Close");
          close.addEventListener("click", () => dialog.close());
          dialog.append(close, list.cloneNode(true));
          // A click beside the list, or on a link to this page.
          dialog.addEventListener("click", ({ target }) => {
            if (target === dialog || target.closest('a[aria-current="page"]')) dialog.close();
          });
          document.body.append(dialog);
        }
        dialog.showModal();
      } catch {
        location.href = contentsLink.href;
      }
    });
  }

  // ---------- Search ----------

  const search = document.createElement("search");
  search.className = "guide-search";
  search.innerHTML = `
    <input type="search" placeholder="Search this guide" aria-label="Search this guide" autocomplete="off" spellcheck="false">
    <div class="search-results" hidden>
      <p role="status"></p>
      <ul></ul>
    </div>`;
  bar.append(search);
  const field = search.querySelector("input");
  const results = search.querySelector(".search-results");
  const status = search.querySelector("[role=status]");
  const found = search.querySelector("ul");
  const limit = 8;

  const plain = (text) => text.normalize("NFKD").replace(/[\u0300-\u036f]/g, "").replace(/[’‘]/g, "'").toLowerCase();

  // Each page is split at its headings, so that a result leads to the right place in it.
  const sectionsOf = (page, url) => {
    const main = page.querySelector("main");
    const title = main.querySelector("h1").textContent;
    const sections = [{ title, heading: "", url, text: "" }];
    for (const element of main.children) {
      if (element.matches(".guide-bar, h1, .see-also, .pager, .published")) continue;
      if (element.matches("h2")) {
        sections.push({ title, heading: element.textContent, url: `${url}#${element.id}`, text: "" });
        continue;
      }
      // Table cells have no space between them in the source.
      for (const cell of element.querySelectorAll("td, th")) cell.append(" ");
      sections.at(-1).text += ` ${element.textContent}`;
    }
    for (const section of sections) {
      section.text = section.text.replace(/\s+/g, " ").trim();
      section.plainTitle = plain(`${title} ${section.heading}`);
      section.plainText = plain(section.text);
    }
    return sections;
  };

  let index;
  const getIndex = () => {
    index ??= (async () => {
      const links = [...(await getContents()).querySelectorAll("a")];
      const pages = await Promise.all(links.map(async ({ href }) => sectionsOf(await load(href), href)));
      return pages.flat();
    })();
    index.catch(() => { index = undefined; });
    return index;
  };

  const excerpt = (section, words) => {
    const at = Math.max(0, Math.min(...words.map((word) => section.plainText.indexOf(word)).filter((i) => i >= 0), Infinity));
    const start = Number.isFinite(at) && at > 50 ? section.text.indexOf(" ", at - 50) + 1 : 0;
    const text = section.text.slice(start, start + 130);
    return `${start ? "…" : ""}${text}${start + 130 < section.text.length ? "…" : ""}`;
  };

  let latest = 0;
  const show = async () => {
    const current = ++latest;
    const words = plain(field.value).split(/\s+/).filter(Boolean);
    if (!words.length) {
      results.hidden = true;
      return;
    }
    let sections;
    try {
      sections = await getIndex();
    } catch {
      if (current !== latest) return;
      found.replaceChildren();
      status.textContent = "Search isn’t available right now. Use the table of contents instead.";
      results.hidden = false;
      return;
    }
    if (current !== latest) return;
    const matches = sections
      .map((section) => {
        let score = 0;
        for (const word of words) {
          const inTitle = section.plainTitle.includes(word);
          if (!inTitle && !section.plainText.includes(word)) return null;
          score += inTitle ? 10 : 1;
        }
        return { section, score: score + (section.heading ? 0 : 1) };
      })
      .filter(Boolean)
      .sort((a, b) => b.score - a.score)
      .slice(0, limit);
    found.replaceChildren(...matches.map(({ section }) => {
      const item = document.createElement("li");
      const link = document.createElement("a");
      link.href = section.url;
      const name = document.createElement("strong");
      name.textContent = section.heading || section.title;
      const text = document.createElement("span");
      text.textContent = excerpt(section, words);
      link.append(name, text);
      if (section.heading) {
        const page = document.createElement("small");
        page.textContent = section.title;
        link.prepend(page);
      }
      item.append(link);
      return item;
    }));
    status.textContent = matches.length ? "" : `No results for “${field.value.trim()}”`;
    results.hidden = false;
  };

  const links = () => [...found.querySelectorAll("a")];
  field.addEventListener("focus", () => {
    getIndex().catch(() => {});
    if (field.value.trim()) show();
  });
  field.addEventListener("input", show);
  search.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && !results.hidden) {
      event.preventDefault();
      if (document.activeElement !== field) field.focus();
      latest++; // focusing the field searches again
      results.hidden = true;
    } else if (event.key === "Enter" && event.target === field && !event.isComposing) {
      links()[0]?.click();
    } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      const all = [field, ...links()];
      const next = all.indexOf(document.activeElement) + (event.key === "ArrowDown" ? 1 : -1);
      if (results.hidden || next < 0 || next >= all.length) return;
      event.preventDefault();
      all[next].focus();
    }
  });
  // Also after a result on this page.
  found.addEventListener("click", () => { results.hidden = true; });
  document.addEventListener("pointerdown", ({ target }) => {
    if (!search.contains(target)) results.hidden = true;
  });
  search.addEventListener("focusout", ({ relatedTarget }) => {
    if (relatedTarget && !search.contains(relatedTarget)) results.hidden = true;
  });
})();
