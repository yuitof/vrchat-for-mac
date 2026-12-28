// SPDX-License-Identifier: MIT
(() => {
  "use strict";

  const root = document.documentElement;
  const motionPreference = window.matchMedia("(prefers-reduced-motion: reduce)");
  const nav = document.getElementById("nav");

  // ---------- Taglines ----------
  // Start with a random tagline, then show the others in a shuffled order. Each new order
  // leaves out the tagline on screen, so the same one never appears twice in a row. Letters
  // come into focus from left to right and blur away from right to left. Either way, the
  // first letter to move has the smallest blur and the last to move has the largest, with
  // most of the growth near the end.

  const taglines = Array.from(document.querySelectorAll(".taglines > span"));
  const taglinePeriod = 5000;
  const letterDuration = 340;
  const letterStagger = 28;
  const smallestBlur = 0; // em, on the first letter to move
  const largestBlur = 0.5; // em, on the last letter to move
  const blurCurve = 3; // 1 grows evenly; higher stays small for longer, then grows sharply
  let current = Math.floor(Math.random() * taglines.length);
  let upcoming = [];

  // Split each tagline into letters, each with its slice of the gradient. Screen readers get
  // the whole sentence from a hidden copy.
  const taglineLetters = taglines.map((tagline) => {
    const text = tagline.textContent.trim();
    const letters = [];
    const visible = document.createElement("span");
    visible.setAttribute("aria-hidden", "true");
    for (const word of text.split(/\s+/)) {
      if (letters.length) visible.append(" ");
      const wordSpan = document.createElement("span");
      wordSpan.className = "tagline-word";
      for (const character of word) {
        const letter = document.createElement("span");
        letter.className = "tagline-letter";
        letter.textContent = character;
        wordSpan.append(letter);
        letters.push(letter);
      }
      visible.append(wordSpan);
    }
    tagline.style.setProperty("--letter-count", letters.length);
    letters.forEach((letter, index) => {
      const position = (index * 100) / Math.max(1, letters.length - 1);
      letter.style.setProperty("--letter-position", `${position}%`);
    });
    const spoken = document.createElement("span");
    spoken.className = "visually-hidden";
    spoken.textContent = text;
    tagline.replaceChildren(spoken, visible);
    tagline.classList.add("has-letters");
    return letters;
  });

  const fadeLetters = async (letters, appearing, startDelay = 0) => {
    const sharp = { opacity: 1, filter: "blur(0)" };
    const animations = letters.map((letter, index) => {
      const order = appearing ? index : letters.length - 1 - index;
      const progress = order / Math.max(1, letters.length - 1);
      const blur = smallestBlur + (largestBlur - smallestBlur) * progress ** blurCurve;
      const blurred = { opacity: 0, filter: `blur(${blur}em)` };
      return letter.animate(appearing ? [blurred, sharp] : [sharp, blurred], {
        duration: letterDuration,
        delay: startDelay + order * letterStagger,
        easing: appearing ? "ease-out" : "ease-in",
        fill: "both",
      });
    });
    await Promise.all(animations.map((animation) => animation.finished));
    return animations;
  };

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
  const rotateTagline = async () => {
    if (!motionPreference.matches && !document.hidden && taglines.length > 1) {
      const outgoing = await fadeLetters(taglineLetters[current], false);
      taglines[current].classList.remove("is-current");
      outgoing.forEach((animation) => animation.cancel());

      current = nextTagline();
      taglines[current].classList.add("is-current");
      const incoming = await fadeLetters(taglineLetters[current], true);
      incoming.forEach((animation) => animation.cancel());
    }
    window.setTimeout(rotateTagline, taglinePeriod);
  };
  taglines[current]?.classList.add("is-current");

  // ---------- Opening ----------
  // In order, with no overlap: the title fades in in the middle of the screen, the tagline
  // writes itself in, the title rises to its place, and as it settles the photo window comes up
  // beneath it. Scroll reveals, including the install options, wait for the window. The inline script in index.html sets .opening before
  // the first paint, only on a fresh visit without reduced motion or a fragment.

  const heroText = document.querySelector(".hero-text");
  const photoWindow = document.querySelector(".window");
  const openingAnimations = [];
  let openingDuration = 0;
  let revealDelay = 0;

  if (root.classList.contains("opening") && heroText && photoWindow) {
    const rect = heroText.getBoundingClientRect();
    const navHeight = nav ? nav.offsetHeight : 0;
    const screenMiddle = navHeight + (window.innerHeight - navHeight) / 2;
    const offset = Math.max(0, screenMiddle - (rect.top + rect.height / 2));

    const titleFadeIn = 700;
    const lettersStart = 450;
    const letterCount = taglineLetters[current]?.length ?? 0;
    const lettersEnd = lettersStart + Math.max(0, letterCount - 1) * letterStagger + letterDuration;
    const riseStart = Math.max(titleFadeIn, lettersEnd) + 400;
    const riseDuration = 1000;
    const riseEnd = riseStart + riseDuration;
    // The window starts 0.3 s before the rise ends, when the title is clear of its space.
    const windowStart = riseEnd - 300;
    const ease = "cubic-bezier(0.22, 1, 0.36, 1)";

    root.classList.remove("opening");
    openingAnimations.push(
      heroText.animate(
        [
          { opacity: 0, transform: `translateY(${offset + 18}px)`, easing: ease },
          { opacity: 1, transform: `translateY(${offset}px)`, offset: titleFadeIn / riseEnd },
          {
            opacity: 1,
            transform: `translateY(${offset}px)`,
            offset: riseStart / riseEnd,
            easing: "cubic-bezier(0.65, 0, 0.35, 1)",
          },
          { opacity: 1, transform: "none" },
        ],
        { duration: riseEnd }
      ),
      photoWindow.animate(
        [
          { opacity: 0, transform: "translateY(72px) scale(0.98)" },
          { opacity: 1, transform: "none" },
        ],
        { duration: 1200, delay: windowStart, easing: ease, fill: "backwards" }
      )
    );
    revealDelay = windowStart + 250;
    openingDuration = riseEnd;

    // The tagline writes itself in once the title has appeared.
    fadeLetters(taglineLetters[current] ?? [], true, lettersStart).then((animations) =>
      animations.forEach((animation) => animation.cancel())
    );

    // Going to the install options skips the rest of the opening.
    const finishOpening = () => openingAnimations.forEach((animation) => animation.finish());
    window.addEventListener("hashchange", finishOpening, { once: true });
  } else {
    root.classList.remove("opening");
  }

  window.setTimeout(rotateTagline, openingDuration + taglinePeriod);

  // ---------- Gallery ----------

  // The photos advance by themselves and loop forward: a copy of the first photo follows the
  // last, and once the gallery settles on the copy it jumps to the real first photo, which looks
  // the same. Rotation pauses while the pointer or focus is in the gallery, while it is off
  // screen or the page is hidden, and with reduced motion.

  const gallery = document.querySelector(".gallery");
  const track = document.getElementById("gallery-track");
  const previous = document.querySelector(".gallery-nav.prev");
  const next = document.querySelector(".gallery-nav.next");
  if (gallery && track && previous && next && track.children.length > 1) {
    const photoCount = track.children.length;
    const photoPeriod = 6000;
    const loopCopy = track.firstElementChild.cloneNode(true);
    loopCopy.setAttribute("aria-hidden", "true");
    loopCopy.inert = true;
    loopCopy.querySelector("img")?.removeAttribute("loading");
    track.append(loopCopy);

    const behavior = () => (motionPreference.matches ? "instant" : "smooth");
    const slideWidth = () => track.clientWidth;
    const currentPhoto = () => Math.round(track.scrollLeft / slideWidth());
    const goTo = (index) => track.scrollTo({ left: index * slideWidth(), behavior: behavior() });

    const goForward = () => {
      if (currentPhoto() >= photoCount) {
        track.scrollTo({ left: 0, behavior: "instant" });
      }
      goTo(currentPhoto() + 1);
    };
    const goBack = () => {
      if (currentPhoto() === 0) {
        track.scrollTo({ left: photoCount * slideWidth(), behavior: "instant" });
      }
      goTo(currentPhoto() - 1);
    };

    // Rotation.
    let pointerInside = false;
    let focusInside = false;
    let onScreen = true;
    let timer = 0;
    const schedule = (delay = photoPeriod) => {
      window.clearTimeout(timer);
      timer = window.setTimeout(advance, delay);
    };
    function advance() {
      if (!motionPreference.matches && !pointerInside && !focusInside && onScreen && !document.hidden) {
        goForward();
      }
      schedule();
    }

    // Jump from the copy to the real first photo once scrolling settles. Browsers without
    // scrollend get there through the debounced scroll event.
    const leaveCopy = () => {
      if (currentPhoto() >= photoCount) track.scrollTo({ left: 0, behavior: "instant" });
    };
    let settle = 0;
    track.addEventListener(
      "scroll",
      () => {
        window.clearTimeout(settle);
        settle = window.setTimeout(leaveCopy, 150);
      },
      { passive: true }
    );
    track.addEventListener("scrollend", leaveCopy);

    previous.addEventListener("click", () => {
      goBack();
      schedule();
    });
    next.addEventListener("click", () => {
      goForward();
      schedule();
    });
    gallery.addEventListener("pointerenter", (event) => {
      if (event.pointerType === "mouse") pointerInside = true;
    });
    gallery.addEventListener("pointerleave", () => {
      pointerInside = false;
      schedule();
    });
    gallery.addEventListener("focusin", () => {
      focusInside = true;
    });
    gallery.addEventListener("focusout", (event) => {
      if (!gallery.contains(event.relatedTarget)) {
        focusInside = false;
        schedule();
      }
    });
    // A swipe or trackpad scroll restarts the wait for the next photo.
    track.addEventListener("pointerdown", () => schedule(), { passive: true });
    track.addEventListener("wheel", () => schedule(), { passive: true });
    if ("IntersectionObserver" in window) {
      new IntersectionObserver((entries) => {
        onScreen = entries[entries.length - 1].isIntersecting;
      }, { threshold: 0.5 }).observe(gallery);
    }

    schedule(openingDuration + photoPeriod);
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
    window.setTimeout(() => reveals.forEach((el) => io.observe(el)), revealDelay);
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

  // The guide's commands get their button here.
  document.querySelectorAll(".article pre").forEach((pre) => {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "copy";
    button.textContent = "Copy";
    button.setAttribute("aria-label", "Copy the command");
    button.dataset.copy = pre.textContent;
    pre.append(button);
  });

  document.querySelectorAll("button.copy[data-copy]").forEach((button) => {
    button.addEventListener("click", async () => {
      const text = button.getAttribute("data-copy");
      try {
        await navigator.clipboard.writeText(text);
        button.textContent = "Copied";
      } catch {
        const range = document.createRange();
        range.selectNodeContents(button.closest(".command-row, pre").querySelector("code"));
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
