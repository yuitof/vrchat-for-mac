// SPDX-License-Identifier: MIT
(() => {
  "use strict";

  const reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  // Reveal elements as they scroll into view, staggering siblings in a grid.
  const reveals = document.querySelectorAll(".reveal");
  if (reduceMotion || !("IntersectionObserver" in window)) {
    reveals.forEach((el) => el.classList.add("in"));
  } else {
    reveals.forEach((el) => {
      const parent = el.parentElement;
      if (parent && parent.matches(".stats, .bento, .milestones, .pipeline")) {
        const index = Array.prototype.indexOf.call(parent.children, el);
        el.style.transitionDelay = `${Math.min(index % 4, 3) * 80}ms`;
      }
    });
    const io = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (entry.isIntersecting) {
            entry.target.classList.add("in");
            io.unobserve(entry.target);
          }
        }
      },
      { rootMargin: "0px 0px -8% 0px", threshold: 0.12 }
    );
    reveals.forEach((el) => io.observe(el));
  }

  // Navigation: hairline once scrolled, and highlight the current section.
  const nav = document.getElementById("nav");
  const links = Array.from(document.querySelectorAll('.nav-links a[href^="#"]'));
  const sections = links
    .map((a) => document.querySelector(a.getAttribute("href")))
    .filter(Boolean);

  // Pipeline: fill the connecting line and light each stage as it passes the middle of the screen.
  const pipeline = document.getElementById("pipeline");
  const stages = pipeline ? Array.from(pipeline.querySelectorAll(".pipe")) : [];

  let ticking = false;
  const onScroll = () => {
    ticking = false;
    const y = window.scrollY;
    nav.classList.toggle("scrolled", y > 8);

    const probe = y + window.innerHeight * 0.35;
    let current = null;
    for (const section of sections) {
      if (section.offsetTop <= probe) current = section.id;
    }
    links.forEach((a) => a.classList.toggle("active", a.getAttribute("href") === `#${current}`));

    if (pipeline && !reduceMotion) {
      const rect = pipeline.getBoundingClientRect();
      const mid = window.innerHeight * 0.55;
      const progress = Math.max(0, Math.min(1, (mid - rect.top) / rect.height));
      pipeline.style.setProperty("--progress", progress.toFixed(3));
      stages.forEach((stage) => {
        stage.classList.toggle("lit", stage.getBoundingClientRect().top < mid);
      });
    }
  };
  window.addEventListener(
    "scroll",
    () => {
      if (!ticking) {
        ticking = true;
        window.requestAnimationFrame(onScroll);
      }
    },
    { passive: true }
  );
  window.addEventListener("resize", onScroll, { passive: true });
  onScroll();
  if (reduceMotion) stages.forEach((stage) => stage.classList.add("lit"));

  // Copy the install command.
  document.querySelectorAll("button.copy[data-copy]").forEach((button) => {
    button.addEventListener("click", async () => {
      const text = button.getAttribute("data-copy");
      try {
        await navigator.clipboard.writeText(text);
        button.textContent = "Copied";
      } catch {
        const range = document.createRange();
        range.selectNodeContents(document.getElementById("install-cmd"));
        const selection = window.getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
        button.textContent = "Press ⌘C";
      }
      button.classList.add("done");
      setTimeout(() => {
        button.textContent = "Copy";
        button.classList.remove("done");
      }, 2000);
    });
  });
})();
