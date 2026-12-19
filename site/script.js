// SPDX-License-Identifier: MIT
(() => {
  "use strict";

  const root = document.documentElement;
  const motionPreference = window.matchMedia("(prefers-reduced-motion: reduce)");
  const nav = document.getElementById("nav");

  // ---------- Taglines ----------
  // Start with a random tagline, then show the others in a shuffled order. Each new order
  // leaves out the tagline on screen, so the same one never appears twice in a row.

  const taglines = Array.from(document.querySelectorAll(".taglines > span"));
  const taglinePeriod = 5000;
  const taglineFadeOut = 650;
  let current = Math.floor(Math.random() * taglines.length);
  let upcoming = [];

  const shuffle = (items) => {
    for (let i = items.length - 1; i > 0; i--) {
      const j = Math.floor(Math.random() * (i + 1));
      [items[i], items[j]] = [items[j], items[i]];
    }
    return items;
  };
  const nextTagline = () => {
    if (!upcoming.length) {
      upcoming = shuffle(taglines.map((_, index) => index).filter((index) => index !== current));
    }
    return upcoming.shift();
  };
  const rotateTagline = () => {
    if (!motionPreference.matches && !document.hidden && taglines.length > 1) {
      taglines[current].classList.remove("is-current");
      current = nextTagline();
      const incoming = taglines[current];
      window.setTimeout(() => incoming.classList.add("is-current"), taglineFadeOut);
    }
    window.setTimeout(rotateTagline, taglinePeriod);
  };
  taglines[current]?.classList.add("is-current");

  // ---------- Opening ----------
  // The title appears in the middle of the screen, rises to its place, and the photo window and
  // the install options come up beneath it. The inline script in index.html sets
  // .opening before the first paint, only without reduced motion, a fragment or a scroll position.

  const heroText = document.querySelector(".hero-text");
  const photoWindow = document.querySelector(".window");
  const install = document.getElementById("install");
  const openingAnimations = [];
  let openingDuration = 0;

  if (root.classList.contains("opening") && heroText && photoWindow && install) {
    const rect = heroText.getBoundingClientRect();
    const navHeight = nav ? nav.offsetHeight : 0;
    const screenMiddle = navHeight + (window.innerHeight - navHeight) / 2;
    const offset = Math.max(0, screenMiddle - (rect.top + rect.height / 2));
    const titleDuration = 2600;
    const riseStart = 0.5;

    root.classList.remove("opening");
    openingAnimations.push(
      heroText.animate(
        [
          { opacity: 0, transform: `translateY(${offset + 18}px)`, easing: "cubic-bezier(0.22, 1, 0.36, 1)" },
          { opacity: 1, transform: `translateY(${offset}px)`, offset: 0.3 },
          { opacity: 1, transform: `translateY(${offset}px)`, offset: riseStart, easing: "cubic-bezier(0.65, 0, 0.35, 1)" },
          { opacity: 1, transform: "none" },
        ],
        { duration: titleDuration }
      ),
      photoWindow.animate(
        [
          { opacity: 0, transform: "translateY(72px) scale(0.98)" },
          { opacity: 1, transform: "none" },
        ],
        {
          duration: 1300,
          delay: titleDuration * (riseStart + 0.12),
          easing: "cubic-bezier(0.22, 1, 0.36, 1)",
          fill: "backwards",
        }
      ),
      install.animate(
        [
          { opacity: 0, transform: "translateY(40px)" },
          { opacity: 1, transform: "none" },
        ],
        {
          duration: 1100,
          delay: titleDuration * (riseStart + 0.24),
          easing: "cubic-bezier(0.22, 1, 0.36, 1)",
          fill: "backwards",
        }
      )
    );
    openingDuration = titleDuration;

    // Going to the install options skips the rest of the opening.
    const finishOpening = () => openingAnimations.forEach((animation) => animation.finish());
    window.addEventListener("hashchange", finishOpening, { once: true });
  } else {
    root.classList.remove("opening");
  }

  window.setTimeout(rotateTagline, openingDuration + taglinePeriod);

  // ---------- Gallery ----------

  const track = document.getElementById("gallery-track");
  const previous = document.querySelector(".gallery-nav.prev");
  const next = document.querySelector(".gallery-nav.next");
  if (track && previous && next) {
    const updateGalleryButtons = () => {
      const end = track.scrollWidth - track.clientWidth;
      previous.disabled = track.scrollLeft <= 2;
      next.disabled = track.scrollLeft >= end - 2;
    };
    const step = (direction) => {
      track.scrollBy({
        left: direction * track.clientWidth,
        behavior: motionPreference.matches ? "auto" : "smooth",
      });
    };
    previous.addEventListener("click", () => step(-1));
    next.addEventListener("click", () => step(1));
    track.addEventListener("scroll", updateGalleryButtons, { passive: true });
    window.addEventListener("resize", updateGalleryButtons, { passive: true });
    updateGalleryButtons();
  }

  // ---------- Install options ----------
  // The Homebrew command shows first; each option shows its own command in its place.

  const toggles = Array.from(document.querySelectorAll(".install-toggle"));
  toggles.forEach((toggle) => {
    toggle.addEventListener("click", () => {
      toggles.forEach((other) => {
        const isOpen = other === toggle;
        other.setAttribute("aria-expanded", String(isOpen));
        document.getElementById(other.getAttribute("aria-controls"))?.classList.toggle("is-open", isOpen);
      });
    });
  });

  // ---------- Scroll reveal ----------

  const reveals = document.querySelectorAll(".reveal");
  if (motionPreference.matches || !("IntersectionObserver" in window)) {
    reveals.forEach((el) => el.classList.add("in"));
  } else {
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

  // ---------- Navigation ----------

  let ticking = false;
  const onScroll = () => {
    ticking = false;
    nav.classList.toggle("scrolled", window.scrollY > 8);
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
  onScroll();

  // ---------- Copy a command ----------

  document.querySelectorAll("button.copy[data-copy]").forEach((button) => {
    button.addEventListener("click", async () => {
      const text = button.getAttribute("data-copy");
      try {
        await navigator.clipboard.writeText(text);
        button.textContent = "Copied";
      } catch {
        const range = document.createRange();
        range.selectNodeContents(button.closest(".command-row").querySelector("code"));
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
