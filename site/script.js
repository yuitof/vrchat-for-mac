// SPDX-License-Identifier: MIT
(() => {
  "use strict";

  const motionPreference = window.matchMedia("(prefers-reduced-motion: reduce)");
  const phrases = document.querySelectorAll(".intro-phrases > span");
  const phraseHold = 5000;
  const phraseLetters = Array.from(phrases, (phrase) => {
    const letters = [];
    const content = document.createDocumentFragment();
    for (const word of phrase.textContent.trim().split(/\s+/)) {
      if (letters.length) content.append(" ");
      const wordSpan = document.createElement("span");
      wordSpan.className = "intro-word";
      for (const character of word) {
        const letter = document.createElement("span");
        letter.className = "intro-letter";
        letter.textContent = character;
        wordSpan.append(letter);
        letters.push(letter);
      }
      content.append(wordSpan);
    }

    // Each letter shows a successive slice of the phrase's gradient.
    phrase.style.setProperty("--letter-count", letters.length);
    letters.forEach((letter, index) => {
      const position = index * 100 / Math.max(1, letters.length - 1);
      letter.style.setProperty("--letter-position", `${position}%`);
    });
    phrase.replaceChildren(content);
    phrase.classList.add("has-letters");
    return letters;
  });

  const fadeLetters = async (letters, appearing) => {
    const startOpacity = appearing ? 0 : 1;
    const animations = letters.map((letter, index) => {
      const order = appearing ? index : letters.length - 1 - index;
      return letter.animate(
        [{ opacity: startOpacity }, { opacity: 1 - startOpacity }],
        { duration: 170, delay: order * 28, easing: "ease-out", fill: "both" }
      );
    });
    await Promise.all(animations.map((animation) => animation.finished));
    return animations;
  };

  let phraseIndex = 0;
  const rotatePhrase = async () => {
    if (!motionPreference.matches && !document.hidden) {
      const outgoing = await fadeLetters(phraseLetters[phraseIndex], false);
      phrases[phraseIndex].classList.remove("is-current");
      outgoing.forEach((animation) => animation.cancel());

      phraseIndex = (phraseIndex + 1) % phrases.length;
      phrases[phraseIndex].classList.add("is-current");
      const incoming = await fadeLetters(phraseLetters[phraseIndex], true);
      incoming.forEach((animation) => animation.cancel());
    }
    window.setTimeout(rotatePhrase, phraseHold);
  };
  window.setTimeout(rotatePhrase, phraseHold);

  // Reveal elements as they scroll into view.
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

  const main = document.getElementById("main");
  const install = document.getElementById("install");

  const nav = document.getElementById("nav");

  let ticking = false;
  const onScroll = () => {
    ticking = false;
    const y = window.scrollY;
    // Finish the crossfade when the install section reaches the navigation.
    const openingDistance = Math.max(1, install.offsetTop - nav.offsetHeight);
    const openingProgress = Math.min(Math.max(0, y) / openingDistance, 1);
    const introOpacity = Math.max(0, 1 - openingProgress / 0.45);
    const installOpacity = Math.max(0, (openingProgress - 0.25) / 0.75);
    main.style.setProperty("--intro-opacity", introOpacity);
    install.style.setProperty("--install-opacity", installOpacity);
    install.classList.toggle("is-visible", installOpacity > 0);
    nav.classList.toggle("scrolled", y > 8);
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

  // Copy a command.
  document.querySelectorAll("button.copy[data-copy]").forEach((button) => {
    button.addEventListener("click", async () => {
      const text = button.getAttribute("data-copy");
      try {
        await navigator.clipboard.writeText(text);
        button.textContent = "Copied";
      } catch {
        const range = document.createRange();
        range.selectNodeContents(button.closest(".terminal-body").querySelector("code"));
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
