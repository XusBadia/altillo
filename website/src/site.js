// Altillo — the site script (ported from the lab/b2 prototype). The hero notch opening with scroll, the live demo with
// scrollytelling, scroll-linked motion (transform/opacity, one rAF loop),
// and the easter eggs.

// Tells the head's safety net that the page script is running.
window.__altillo = true;

const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const clamp = (v, a = 0, b = 1) => Math.min(b, Math.max(a, v));
const lerp = (a, b, t) => a + (b - a) * t;
const easeOut = (t) => 1 - Math.pow(1 - t, 3);
const easeInOut = (t) => (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2);

// The page's language drives the demo, the eggs and our own strings.
const HTML_LANG = (document.documentElement.lang || "en").toLowerCase();
const LOCALE = ["ca", "es"].find((l) => HTML_LANG.startsWith(l)) || "en";
// Catalan falls back to Spanish, then English, if a string has no Catalan yet.
const tr = (en, es, ca) => (LOCALE === "ca" ? ca ?? es ?? en : LOCALE === "es" ? es : en);

const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches;
const mqNarrowNav = matchMedia("(max-width: 940px)");
const mqSteps = matchMedia("(min-width: 1300px)");

const hero = $("#hero");
const pin = $(".hero__pin");
const nav = $("#nav");
const nightBand = $(".band--night");
const H = {
  slab: $(".hero__slab"),
  open: $(".hero__open"),
  parts: $$(".hero__open > *"),
  ears: $(".hero__ears"),
  copy: $(".hero__copy"),
  glow: $(".hero__glow"),
  notch: $(".hero__notch"),
};

/* ==========================================================================
   Geometry, cached on resize (transforms never feed back into layout).
   ========================================================================== */
let vh = innerHeight;
let sx0 = 0.44, sy0 = 0.155, dy = 180; // pill/panel ratios; panel − pill height
let dx0 = 0; // how far the pill's centre sits right of the panel's (lopsided ears)
let docH = 0;
const rises = $$("[data-rise]").map((el) => ({ el, top: 0, h: 0 }));
const closing = { ears: $(".closing__ears"), closed: $(".closing__closed"), glow: $(".closing__glow"), house: $(".closing__ears .an-house") };

// The resting notch is the camera's band plus the ears hanging off it: the
// black shape is the union of all of them.
function shapeRect(el) {
  let { left, right, top, bottom } = el.getBoundingClientRect();
  for (const c of el.children) {
    const r = c.getBoundingClientRect();
    if (!r.width) continue;
    left = Math.min(left, r.left); right = Math.max(right, r.right);
    top = Math.min(top, r.top); bottom = Math.max(bottom, r.bottom);
  }
  return { left, right, width: right - left, height: bottom - top };
}

const docTop = (el) => { let y = 0; for (let n = el; n; n = n.offsetParent) y += n.offsetTop; return y; };

function measure() {
  vh = innerHeight;
  const o = H.open.getBoundingClientRect();
  const e = shapeRect(H.ears);
  if (o.width && o.height) {
    sx0 = e.width / o.width;
    dx0 = (e.left + e.right) / 2 - (o.left + o.width / 2);
    sy0 = e.height / o.height;
    dy = o.height - e.height;
  }
  for (const r of rises) { r.top = docTop(r.el); r.h = r.el.offsetHeight; }
  docH = document.documentElement.scrollHeight;
}

/* ==========================================================================
   Hero: on load the closed notch springs open into the Shelf (~0.8 s, a
   small overshoot like the app's spring), and the halo fades in. Scrolling
   only adds depth: a brighter, wider halo and a touch of parallax.
   ========================================================================== */
const OPEN_DELAY = 420, OPEN_MS = 720;
let t0 = Infinity;     // when the opening starts
let v = reduce ? 1 : 0;
const backOut = (t) => { const c1 = 0.55, c3 = c1 + 1; return 1 + c3 * Math.pow(t - 1, 3) + c1 * Math.pow(t - 1, 2); };

function paintHero(v, y) {
  const ex = backOut(clamp(v / 0.78));
  const ey = backOut(clamp((v - 0.06) / 0.94));
  H.slab.style.transform = v >= 1 ? "none" : `translateX(${lerp(dx0, 0, ex).toFixed(2)}px) scale(${lerp(sx0, 1, ex).toFixed(4)}, ${lerp(sy0, 1, ey).toFixed(4)})`;
  H.ears.style.opacity = (1 - clamp(v / 0.18)).toFixed(3);
  const c = easeOut(clamp((v - 0.3) / 0.6));
  for (const el of H.parts) {
    el.style.opacity = c.toFixed(3);
    el.style.transform = c >= 1 ? "none" : `translateY(${(-(1 - c) * 8).toFixed(2)}px) scale(${(0.965 + 0.035 * c).toFixed(4)})`;
  }
  const s = reduce ? 0 : clamp(y / (vh * 0.9));
  const e = easeOut(clamp(v));
  H.glow.style.opacity = ((0.15 + 0.7 * e) * (1 + 0.22 * s)).toFixed(3);
  H.glow.style.transform = `translateY(${(-(1 - e) * dy * 0.8).toFixed(1)}px) scale(${((0.72 + 0.28 * e) * (1 + 0.14 * s)).toFixed(4)}, ${((0.55 + 0.45 * e) * (1 + 0.1 * s)).toFixed(4)})`;
  H.copy.style.transform = s > 0 ? `translateY(${(Math.min(y, vh) * 0.08).toFixed(1)}px)` : "none";
}

/* ==========================================================================
   The frame loop: runs only while something is moving.
   ========================================================================== */
let raf = 0;
const kick = () => { if (!raf) raf = requestAnimationFrame(frame); };

function frame() {
  raf = 0;
  const y = scrollY;

  // Hero
  if (y < vh * 1.4 || v < 1) {
    if (!reduce) v = clamp((performance.now() - t0) / OPEN_MS);
    paintHero(v, y);
    if (v < 1 && t0 !== Infinity) kick();
  }

  // Nav
  if (mqNarrowNav.matches) nav.classList.toggle("is-scrolled", y > 8);
  else nav.classList.toggle("is-visible", y > 160);
  if (nightBand) {
    nav.classList.toggle("is-dark", nightBand.getBoundingClientRect().top <= 56);
  }

  if (!reduce) {
    // Big panels rise and settle: 32 px and 0.97 → in place.
    for (const r of rises) {
      const t = easeOut(clamp((y + vh - r.top) / (vh * 0.5)));
      if (r.t === t) continue;
      r.t = t;
      r.el.style.willChange = t > 0 && t < 1 ? "transform, opacity" : "";
      r.el.style.transform = t >= 1 ? "none" : `translateY(${((1 - t) * 32).toFixed(1)}px) scale(${(0.97 + 0.03 * t).toFixed(4)})`;
      r.el.style.opacity = t >= 1 ? "" : (0.6 + 0.4 * t).toFixed(3);
    }

    // Lights off as you reach the footer.
    const q = easeInOut(clamp(1 - (docH - (y + vh)) / 280));
    if (closing.q !== q) {
      closing.q = q;
      closing.ears.style.opacity = (1 - q).toFixed(3);
      closing.closed.style.opacity = q.toFixed(3);
      closing.glow.style.opacity = (1 - 0.88 * q).toFixed(3);
      closing.glow.style.transform = `scale(${(1 - 0.22 * q).toFixed(4)})`;
      if (closing.house) closing.house.style.setProperty("--an-lit", (1 - q).toFixed(3));
    }
  }
}

measure();
paintHero(v, scrollY);
addEventListener("scroll", kick, { passive: true });
let onResizeMore = () => {};
addEventListener("resize", () => { measure(); bentoCols(); onResizeMore(); kick(); });
new ResizeObserver(() => { measure(); kick(); }).observe(document.body);

const ready = () => {
  measure();
  requestAnimationFrame(() => hero.classList.add("is-loaded"));
  // The headline's blur only needs its own layer while it sharpens.
  setTimeout(() => hero.classList.add("is-settled"), reduce ? 0 : 1500);
  if (!reduce) setTimeout(() => { t0 = performance.now(); kick(); }, OPEN_DELAY);
  kick();
};
// Don't wait for every image and audio file: start as soon as we run
// (module scripts run after parsing), and re-measure once all has loaded.
ready();
addEventListener("load", () => { measure(); kick(); }, { once: true });

/* ==========================================================================
   Arrivals: headline lines, reveals, staggers, rings that fill.
   ========================================================================== */
// Short groups (principles) arrive together in a stagger; the tall bento
// arrives cell by cell, staggered only across each row.
const stagger = $$("[data-stagger]");
stagger.forEach((g) => [...g.children].forEach((c, i) => c.style.setProperty("--i", i)));
const bentoCells = $$(".bento > .cell:not([data-rise])");
const bentoCols = () => {
  const b = $(".bento");
  for (const c of bentoCells) c.style.setProperty("--i", Math.round((c.offsetLeft / b.clientWidth) * 3));
};
bentoCols();

const fills = $$("[data-fill]");
if (!reduce) {
  for (const f of fills) {
    $$(".an-bar[data-v]", f).forEach((b) => b.style.setProperty("--v", 0));
    $$("[data-count]", f).forEach((n) => (n.textContent = "0"));
  }
}
function fill(f) {
  $$(".an-bar[data-v]", f).forEach((b) => b.style.setProperty("--v", b.dataset.v));
  $$("[data-count]", f).forEach((n) => {
    const to = +n.dataset.count;
    const t0 = performance.now();
    const step = (now) => {
      const t = clamp((now - t0) / 1400);
      n.textContent = Math.round(to * (1 - Math.pow(1 - t, 3)));
      if (t < 1) requestAnimationFrame(step);
    };
    requestAnimationFrame(step);
  });
}

// Printing: every bar and number at its final value, no animation.
addEventListener("beforeprint", () => {
  for (const f of fills) {
    $$(".an-bar[data-v]", f).forEach((b) => b.style.setProperty("--v", b.dataset.v));
    $$("[data-count]", f).forEach((n) => (n.textContent = n.dataset.count));
  }
});

const arrivals = [...$$(".lines"), ...$$(".reveal"), ...stagger.filter((g) => !g.classList.contains("bento")), ...bentoCells, ...fills];
if (reduce || !("IntersectionObserver" in window)) {
  arrivals.forEach((el) => el.classList.add("is-in"));
  fills.forEach(fill);
} else {
  const io = new IntersectionObserver((entries) => {
    for (const e of entries) {
      if (!e.isIntersecting) continue;
      e.target.classList.add("is-in");
      if (e.target.hasAttribute("data-fill")) fill(e.target);
      io.unobserve(e.target);
    }
  }, { rootMargin: "0px 0px -12% 0px", threshold: 0.15 });
  arrivals.forEach((el) => io.observe(el));
}

/* ==========================================================================
   Try it: the live demo, driven by the steps (desktop) or chips (narrow).
   ========================================================================== */
const demoEl = $("#demo");
const steps = $$(".step");
const chips = $$(".try__chips [data-show]");
const now = $(".try__now");
const titles = Object.fromEntries(steps.map((s) => [s.dataset.module, $(".step__title", s).textContent.trim()]));
const norm = (m) => (m === "nowplaying" || m === "now-playing" ? "music" : m);

// The demo loads on its own, after the hero is already moving: the hero
// never waits for it, and if it can't load, the section bows out.
async function mountTry() {
  let mountDemo;
  try {
    ({ mountDemo } = await import("./demo/demo.js"));
  } catch (err) {
    const tryEl = $(".try");
    tryEl?.setAttribute("hidden", "");
    // "Features" links then land on the bento instead.
    tryEl?.removeAttribute("id");
    $(".bento-wrap")?.setAttribute("id", "features");
    console.warn("Altillo demo unavailable", err);
    return false;
  }
  const demo = mountDemo(demoEl, { locale: LOCALE, autoAgent: false, initialShelf: ["shot", "notes", "link"] });
  window.altilloDemo = demo;
  let active = null;

  let viaScroll = false;
  function setActive(id) {
    id = norm(id);
    if (!titles[id] || id === active) return;
    active = id;
    steps.forEach((s) => {
    const on = s.dataset.module === id;
    s.classList.toggle("is-active", on);
    const b = $(".step__btn", s);
    if (on) b.setAttribute("aria-current", "step"); else b.removeAttribute("aria-current");
  });
    chips.forEach((c) => {
      const on = c.dataset.show === id;
      c.setAttribute("aria-pressed", String(on));
      if (on && !mqSteps.matches && c.parentElement.scrollWidth > c.parentElement.clientWidth) {
        c.parentElement.scrollTo({ left: c.offsetLeft - (c.parentElement.clientWidth - c.offsetWidth) / 2, behavior: reduce ? "auto" : "smooth" });
      }
    });
    if (now) {
      // Announce what the reader chose (a click, a chip, phones), not every
      // step that scrolling carries past on desktop.
      now.setAttribute("aria-live", viaScroll ? "off" : "polite");
      now.textContent = titles[id];
    }
  }
  chips.forEach((c) => c.setAttribute("aria-pressed", "false"));

  // Show a module. The Drawer is about the menu bar, so after the notch has
  // shown the tucked strip it closes again, leaving the menu bar in focus.
  let drawerTimer = 0;
  let weTucked = false;
  function showModule(id) {
    clearTimeout(drawerTimer);
    // Leaving the Drawer step: bring the menu bar icons back (the demo's own
    // tray toggle), so later features don't carry the Drawer strip.
    if (id !== "drawer" && weTucked && demo.state.drawerTucked) {
      demoEl.querySelector('.dm-tray__toggle[aria-pressed="true"]')?.click();
    }
    if (id !== "drawer") weTucked = false;
    else if (!demo.state.drawerTucked) weTucked = true;
    demo.show(id);
    if (id === "drawer") {
      drawerTimer = setTimeout(() => {
        if (active === "drawer" && !paused && demo.state.drawerTucked) demo.close();
      }, 1700);
    }
  }

  // The user always wins: once they reach into the demo, scrolling stops
  // driving it until they pick a step, press Resume, or leave and come back.
  const pill = $(".try__paused");
  let paused = false;
  let centered = null;
  function setPaused(on) {
    paused = on;
    if (pill) pill.hidden = !on;
  }
  // The caption under the frame (its hint and Reset) isn't reaching in.
  const takeWheel = (e) => { if (e.target.closest?.(".dm-caption")) return; if (mqSteps.matches) { setPaused(true); clearTimeout(drawerTimer); } };
  demoEl.addEventListener("pointerdown", takeWheel, true);
  // Action keys only: moving focus with Tab (or pressing modifiers) isn't taking over.
  const PASSIVE_KEYS = new Set(["Tab", "Shift", "Control", "Alt", "Meta", "CapsLock"]);
  demoEl.addEventListener("keydown", (e) => { if (!PASSIVE_KEYS.has(e.key)) takeWheel(e); }, true);
  $(".try__resume")?.addEventListener("click", () => {
    setPaused(false);
    const id = centered || active;
    if (id) { setActive(id); showModule(id); }
  });

  // Any step or chip is also a button.
  document.addEventListener("click", (e) => {
    const m = e.target.closest("[data-moment]");
    if (m) {
      const id = m.dataset.moment;
      setPaused(true);
      setActive(id);
      showModule(id);
      if (id === "music") {
        setTimeout(() => {
          const playBtn = demoEl.querySelector(".dm-play");
          if (playBtn && playBtn.getAttribute("aria-pressed") !== "true") playBtn.click();
        }, 120);
      }
      return;
    }
    const b = e.target.closest("[data-show]");
    if (!b) return;
    setPaused(false);
    setActive(b.dataset.show);
    showModule(b.dataset.show);
  });
  // Playing inside the demo keeps the steps and chips in sync.
  demo.on("module-shown", (d) => setActive(d.module));

  if ("IntersectionObserver" in window) {
    // Desktop scrollytelling: the step crossing the middle of the screen wins.
    const sio = new IntersectionObserver((entries) => {
      if (!mqSteps.matches) return;
      for (const e of entries) {
        if (!e.isIntersecting) continue;
        centered = e.target.dataset.module;
        if (!paused && centered !== active) { viaScroll = true; setActive(centered); viaScroll = false; showModule(centered); }
      }
    }, { rootMargin: "-50% 0px -50% 0px", threshold: 0 });
    steps.forEach((s) => sio.observe(s));
    // Leaving the section hands the wheel back to scrolling.
    new IntersectionObserver((entries) => {
      for (const e of entries) if (!e.isIntersecting) setPaused(false);
    }).observe($(".try"));
  }

  // Chips and phones: don't greet them with a closed notch. Show the Shelf,
  // and mark its chip, as soon as the demo is up.
  if (!mqSteps.matches) { setActive("shelf"); showModule("shelf"); }

  // The chip row fades on the side that has more to scroll to.
  const chipRow = $(".try__chips");
  const chipEdges = () => {
    const max = chipRow.scrollWidth - chipRow.clientWidth;
    chipRow.classList.toggle("is-start", chipRow.scrollLeft < 4);
    chipRow.classList.toggle("is-end", max > 0 && chipRow.scrollLeft > max - 4);
  };
  chipRow.addEventListener("scroll", chipEdges, { passive: true });
  onResizeMore = chipEdges;
  chipEdges();

  // Center the sticky demo on its real height.
  new ResizeObserver(() => $(".try__grid").style.setProperty("--demo-h", `${demoEl.offsetHeight}px`)).observe(demoEl);
  measure();
  kick();
  return true;
}
const tryReady = mountTry();

/* ==========================================================================
   Easter eggs: the shared engine, plus two of B's own.
   ========================================================================== */
// The hero doesn't need them: load the engine once everything else has.
async function loadEggs() {
  const [{ mountEggs }, demoOk] = await Promise.all([import("./eggs/eggs.js"), tryReady]);
  const eggs = mountEggs({
    locale: LOCALE,
    // Demo eggs only when there's a demo to find them in.
    demoRoot: demoOk ? demoEl : null,
    selectors: {
      logo: ".nav .brand, .hero__bar .brand",
      heroNotch: ".hero__notch",
      footer: ".footer__inner nav",
    },
    // The dragon egg points to our own Aurio card, not away from the page.
    aurioHref: "#aurio",
  });
  window.altilloEggs = eggs;

  // 1. The moth: linger by the light and one finds it.
  const MOTH = `<svg viewBox="0 0 22 18" fill="currentColor" aria-hidden="true"><path d="M11 5c.6 0 1 .5 1 1.2v7.6c0 .7-.4 1.2-1 1.2s-1-.5-1-1.2V6.2C10 5.5 10.4 5 11 5Z"/><path d="M10 7.5C7.8 3.6 3.6 1.4 1.2 2.4-.6 3.2.9 8.2 4.6 9.4 2.5 10.6 2 13.6 3.6 14.4c1.9 1 4.8-1.5 6.4-4.6Z" opacity=".9"/><path d="M12 7.5c2.2-3.9 6.4-6.1 8.8-5.1 1.8.8.3 5.8-3.4 7 2.1 1.2 2.6 4.2 1 5-1.9 1-4.8-1.5-6.4-4.6Z" opacity=".9"/><path d="M10.6 5.2 9 2.4M11.4 5.2 13 2.4" stroke="currentColor" stroke-width=".7" fill="none"/></svg>`;
  let mothBusy = false;
  eggs.register({
    id: "moth",
    icon: "bulb",
    title: tr("Moth", "Polilla", "Arna"),
    hint: tr("Linger by the light.", "Quédate cerca de la luz.", "Queda’t a prop del llum."),
    message: tr("A moth found the light.", "Una polilla ha encontrado la luz.", "Una arna ha trobat el llum."),
    requires: ["heroNotch"],
    trigger: ({ found, listen }) => {
      let timer = 0;
      const stop = () => { clearTimeout(timer); timer = 0; };
      const near = (x, y) => {
        const r = H.notch.getBoundingClientRect();
        return Math.hypot(x - (r.left + r.width / 2), y - r.bottom) < Math.max(200, r.width * 0.42);
      };
      listen(pin, "pointermove", (e) => {
        if (e.pointerType !== "mouse") return;
        if (v > 0.6 && near(e.clientX, e.clientY)) { if (!timer) timer = setTimeout(() => { timer = 0; found(); }, 3200); }
        else stop();
      });
      listen(pin, "pointerleave", stop);
      // Touch: a long press on the light.
      listen(H.notch, "pointerdown", (e) => { if (e.pointerType !== "mouse") { stop(); timer = setTimeout(() => { timer = 0; found(); }, 1100); } });
      listen(H.notch, "pointerup", stop);
      listen(H.notch, "pointercancel", stop);
      return stop;
    },
    reveal: ({ peek }) => {
      peek(tr("A moth found the light.", "Una polilla ha encontrado la luz.", "Una arna ha trobat el llum."), { icon: "bulb" });
      if (reduce || mothBusy) return;
      mothBusy = true;
      const r = H.notch.getBoundingClientRect();
      const pr = pin.getBoundingClientRect();
      const m = document.createElement("div");
      m.className = "moth";
      m.style.setProperty("--moth-y", `${r.bottom - pr.top + 90}px`);
      m.innerHTML = `<div class="moth__orbit"><div class="moth__body">${MOTH}</div></div>`;
      pin.append(m);
      setTimeout(() => { m.remove(); mothBusy = false; }, 5400);
    },
  });

  // 2. The grand tour: open every room of the demo by your own hand.
  if (demoOk) eggs.register({
    id: "grand-tour",
    icon: "house",
    title: tr("Grand tour", "Visita completa", "Visita completa"),
    hint: tr("Open every room in the demo yourself.", "Abre tú mismo todas las estancias de la demo.", "Obre tu mateix totes les estances de la demo."),
    message: tr("Every room seen. Make yourself at home.", "Ya lo has visto todo. Estás en tu casa.", "Ja ho has vist tot. Ets a casa teva."),
    requires: ["demoRoot"],
    trigger: ({ found, listen, onDemo }) => {
      let last = 0;
      const seen = new Set();
      const mark = () => (last = performance.now());
      listen(document, "pointerdown", mark, true);
      listen(document, "keydown", mark, true);
      onDemo("module-shown", (d) => {
        if (performance.now() - last > 1500) return;
        seen.add(norm(d.module));
        if (Object.keys(titles).every((id) => seen.has(id))) { seen.clear(); found(); }
      });
    },
  });
}
const idle = window.requestIdleCallback || ((fn) => setTimeout(fn, 200));
if (document.readyState === "complete") idle(loadEggs);
else addEventListener("load", () => idle(loadEggs), { once: true });

/* ==========================================================================
   Beside the notch — Live Ears Configurator
   ========================================================================== */
function mountEarsLab() {
  const root = $("#ears");
  if (!root) return;
  const leftSlot = $("#ears-left", root);
  const rightSlot = $("#ears-right", root);
  const caption = $("#ears-caption", root);
  if (!leftSlot || !rightSlot) return;

  const SNIPPETS = {
    calendar: `<i class="an-i an-i--calendar"></i><span class="an-fear__fig an-amber">12 min</span><span class="an-fear__title an-2">${tr("Standup", "Reunión", "Reunió")}</span>`,
    music: `<span class="an-fear-sleeve"><span class="an-art"></span></span><span class="an-fear__title">Azotea</span><span class="an-eq4"><i></i><i></i><i></i><i></i></span>`,
    usage: `<span class="an-ring is-warning"><svg viewBox="0 0 100 100"><circle class="an-ring__track" cx="50" cy="50" r="41.4" stroke-width="17.1"/><circle class="an-ring__arc" cx="50" cy="50" r="41.4" stroke-width="17.1" pathLength="100" stroke-dasharray="85 100" transform="rotate(-90 50 50)"/></svg></span><span class="an-fear__fig" style="color: var(--an-mustard)">85</span><span class="an-fear__name">Claude</span>`,
    agents: `<i class="an-knock"></i><span class="an-fear__title an-amber">Claude</span>`,
    shelf: `<i class="an-house"></i><span class="an-fear__fig">6</span><span class="an-fear__title an-2">${tr("files", "archivos", "fitxers")}</span>`,
    timer: `<i class="an-i an-i--clock"></i><span class="an-fear__fig an-amber">14:20</span><span class="an-fear__title an-2">${tr("Focus", "Foco", "Focus")}</span>`,
    none: "",
  };

  const PRESETS = {
    meeting: {
      left: "calendar",
      right: "music",
      text: tr("A meeting is coming up — Altillo surfaces it beside what's playing.", "Empieza una reunión — Altillo la sube junto a lo que suena.", "Comença una reunió — Altillo la puja al costat del que sona."),
    },
    agent: {
      left: "agents",
      right: "usage",
      text: tr("Claude knocks on the door while your session quota stays in view.", "Claude llama a la puerta mientras tu cuota sigue a la vista.", "Claude truca a la porta mentre la teva quota continua a la vista."),
    },
    focus: {
      left: "timer",
      right: "shelf",
      text: tr("Focus timer running on the left, your temporary files waiting on the right.", "Temporizador de foco a la izquierda y tus archivos temporales a la derecha.", "Temporitzador de focus a l'esquerra i els teus fitxers temporals a la dreta."),
    },
  };

  const notchWrap = $(".ears-lab__notch-wrap", root);
  let state = { left: "calendar", right: "music", preset: "meeting" };

  function popNotch() {
    if (!notchWrap || reduce) return;
    notchWrap.classList.remove("is-pop");
    void notchWrap.offsetWidth;
    notchWrap.classList.add("is-pop");
  }

  function render(animate = false) {
    const lHtml = SNIPPETS[state.left] || "";
    const rHtml = SNIPPETS[state.right] || "";
    leftSlot.innerHTML = lHtml ? `<span class="an-fear__in">${lHtml}</span>` : "";
    rightSlot.innerHTML = rHtml ? `<span class="an-fear__in">${rHtml}</span>` : "";
    leftSlot.hidden = !lHtml;
    rightSlot.hidden = !rHtml;

    $$("[data-ear-left]", root).forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.earLeft === state.left)));
    $$("[data-ear-right]", root).forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.earRight === state.right)));
    $$("[data-ear-preset]", root).forEach((b) => b.setAttribute("aria-pressed", String(b.dataset.earPreset === state.preset)));
    if (animate) popNotch();
  }

  const leftCycle = ["calendar", "agents", "usage", "timer", "none"];
  const rightCycle = ["music", "shelf", "usage", "timer", "none"];

  root.addEventListener("click", (e) => {
    if (e.target.closest("#ears-left")) {
      const next = leftCycle[(leftCycle.indexOf(state.left) + 1) % leftCycle.length];
      state = { ...state, left: next, preset: "" };
      render(true);
      return;
    }
    if (e.target.closest("#ears-right")) {
      const next = rightCycle[(rightCycle.indexOf(state.right) + 1) % rightCycle.length];
      state = { ...state, right: next, preset: "" };
      render(true);
      return;
    }
    const presetBtn = e.target.closest("[data-ear-preset]");
    if (presetBtn) {
      const key = presetBtn.dataset.earPreset;
      const p = PRESETS[key];
      if (!p) return;
      state = { left: p.left, right: p.right, preset: key };
      if (caption) caption.textContent = p.text;
      render(true);
      return;
    }
    const leftBtn = e.target.closest("[data-ear-left]");
    if (leftBtn) {
      state = { ...state, left: leftBtn.dataset.earLeft, preset: "" };
      if (caption) caption.textContent = tr("Custom layout — each side grows to fit what it says.", "Combinación propia — cada lado crece lo justo para lo que dice.", "Combinació pròpia — cada costat creix el just per al que diu.");
      render(true);
      return;
    }
    const rightBtn = e.target.closest("[data-ear-right]");
    if (rightBtn) {
      state = { ...state, right: rightBtn.dataset.earRight, preset: "" };
      if (caption) caption.textContent = tr("Custom layout — each side grows to fit what it says.", "Combinación propia — cada lado crece lo justo para lo que dice.", "Combinació pròpia — cada costat creix el just per al que diu.");
      render(true);
    }
  });

  render(false);
}
mountEarsLab();

/* ==========================================================================
   Interactive Night Bento micro-UIs (Home Assistant lights & Mail code copy)
   ========================================================================== */
document.addEventListener("click", (e) => {
  const tile = e.target.closest(".mini-home__tile");
  if (tile) {
    const on = tile.getAttribute("aria-pressed") !== "true";
    tile.setAttribute("aria-pressed", String(on));
    const stateEl = tile.querySelector(".mini-home__state");
    if (stateEl) stateEl.textContent = on ? (tile.dataset.on || "On") : (tile.dataset.off || "Off");
    return;
  }
  const copyBtn = e.target.closest(".mini-mail__copy");
  if (copyBtn) {
    const code = copyBtn.dataset.code || "482910";
    navigator.clipboard?.writeText(code).catch(() => {});
    const original = copyBtn.dataset.label || copyBtn.textContent;
    copyBtn.dataset.label = original;
    copyBtn.textContent = tr("Copied ✓", "Copiado ✓", "Copiat ✓");
    clearTimeout(copyBtn._t);
    copyBtn._t = setTimeout(() => { copyBtn.textContent = original; }, 1800);
  }
});

/* ==========================================================================
   Interactive "Everything up there" Bento — Every card responds on click
   ========================================================================== */
function mountBentoInteractions() {
  const bento = $(".bento");
  if (!bento) return;

  // 1. AI Usage: clicking Refresh spins and replays the bar + counter fill.
  const refreshBtn = $(".an-accessory__refresh", bento);
  const usageNotch = refreshBtn?.closest("[data-fill]");
  refreshBtn?.addEventListener("click", () => {
    refreshBtn.classList.remove("is-spinning");
    void refreshBtn.offsetWidth;
    refreshBtn.classList.add("is-spinning");
    if (usageNotch && !reduce) {
      $$(".an-bar[data-v]", usageNotch).forEach((b) => b.style.setProperty("--v", 0));
      requestAnimationFrame(() => requestAnimationFrame(() => fill(usageNotch)));
    }
  });

  // 2. Shelf: clicking any file tile selects it with the warm amber pool.
  bento.addEventListener("click", (e) => {
    const tile = e.target.closest(".an-shelf__row .an-tile");
    if (!tile) return;
    const row = tile.closest(".an-shelf__row");
    $$(".an-tile", row).forEach((t) => {
      t.classList.remove("is-selected");
      t.querySelector(".an-tile__pool")?.remove();
    });
    tile.classList.add("is-selected");
    const thing = tile.querySelector(".an-tile__thing");
    if (thing) {
      const pool = document.createElement("span");
      pool.className = "an-tile__pool";
      thing.append(pool);
    }
  });

  // 3. Calendar: Join button + clickable event rows.
  const calJoin = $(".mini-cal .an-btn--primary", bento);
  calJoin?.addEventListener("click", () => {
    const joined = calJoin.dataset.joined === "1";
    calJoin.dataset.joined = joined ? "0" : "1";
    if (!calJoin.dataset.orig) calJoin.dataset.orig = calJoin.textContent.trim();
    calJoin.textContent = joined ? calJoin.dataset.orig : tr("Joined ✓", "Dentro ✓", "Dins ✓");
  });
  bento.addEventListener("click", (e) => {
    const row = e.target.closest(".mini-cal .an-event-row");
    if (!row) return;
    $$(".mini-cal .an-event-row", bento).forEach((r) => r.classList.toggle("is-active", r === row));
  });

  // 4. Now Playing: Play/Pause + Prev/Next track cycling (with real album covers!) + progress tick.
  const player = $(".mini-player .an-player", bento);
  if (player) {
    const tracks = [
      { title: "Azotea", by: "Estudio Altillo", label: "AZOTEA", cover: "/media/azotea-cover.webp", pos: 34 },
      { title: "Luz de tarde", by: "Estudio Altillo", label: "LUZ DE TARDE", cover: "/media/luz-de-tarde-cover.webp", pos: 58 },
      { title: "Último tranvía", by: "Estudio Altillo", label: "TRANVÍA", cover: "/media/ultimo-tranvia-cover.webp", pos: 19 },
    ];
    let idx = 0;
    let playing = true;
    let pos = tracks[0].pos;
    player.classList.add("is-playing");
    const titleEl = $(".an-player__title", player);
    const byEl = $(".an-player__by span", player);
    const artEl = $(".an-art", player);
    const artLabelEl = $(".an-art > span", player);
    const groove = $(".an-groove", player);
    const playBtn = $(".an-controls .an-btn--primary", player);
    const prevBtn = $(".an-i--prev", player)?.closest(".an-btn");
    const nextBtn = $(".an-i--next", player)?.closest(".an-btn");

    const paintTrack = () => {
      const t = tracks[idx];
      if (titleEl) titleEl.textContent = t.title;
      if (byEl) byEl.textContent = t.by;
      if (artEl) artEl.style.backgroundImage = `url("${t.cover}")`;
      if (artLabelEl) artLabelEl.textContent = t.label;
      pos = t.pos;
      groove?.style.setProperty("--v", String(pos));
    };

    playBtn?.addEventListener("click", () => {
      playing = !playing;
      player.classList.toggle("is-playing", playing);
      const icon = playBtn.querySelector("i");
      if (icon) icon.className = playing ? "an-i an-i--pause" : "an-i an-i--play";
    });
    prevBtn?.addEventListener("click", () => { idx = (idx + tracks.length - 1) % tracks.length; paintTrack(); });
    nextBtn?.addEventListener("click", () => { idx = (idx + 1) % tracks.length; paintTrack(); });

    if (!reduce) {
      setInterval(() => {
        if (!playing) return;
        pos = (pos + 0.6) % 100;
        groove?.style.setProperty("--v", pos.toFixed(1));
      }, 600);
    }
  }

  // 5. Mirror: clicking Mirrored flips the live studio photograph smoothly.
  const mirrorBtn = $(".an-mirror__controls .an-btn", bento);
  const mirrorGlass = $(".an-mirror .an-glass", bento);
  mirrorBtn?.addEventListener("click", () => {
    mirrorGlass?.classList.toggle("is-mirrored");
  });

  // 6. Live Agents: Allow / Allow for this session / Deny resolves with Replay.
  const agentCard = $(".an-agent-card", bento);
  const agentActions = agentCard?.querySelector(".an-agent-card__actions");
  if (agentCard && agentActions) {
    const originalHTML = agentActions.innerHTML;
    agentActions.addEventListener("click", (e) => {
      const btn = e.target.closest(".an-btn");
      if (!btn) return;
      if (btn.dataset.replay === "1") {
        agentCard.classList.remove("is-resolved");
        agentActions.innerHTML = originalHTML;
        return;
      }
      const isPrimary = btn.classList.contains("an-btn--primary");
      const label = isPrimary
        ? tr("Allowed ✓", "Permitido ✓", "Permès ✓")
        : btn.textContent.trim().toLowerCase().includes("session") || btn.textContent.trim().toLowerCase().includes("sesi")
          ? tr("Allowed for session ✓", "Permitido esta sesión ✓", "Permès aquesta sessió ✓")
          : tr("Denied", "Denegado", "Denegat");
      agentCard.classList.add("is-resolved");
      agentActions.innerHTML = `<span class="an-stamp">${label}</span><span class="an-spacer"></span><span class="an-btn an-btn--quiet an-btn--28" data-replay="1">${tr("Replay", "Repetir", "Repeteix")}</span>`;
    });
  }

  // 7. Ask: clicking the prompt or send arrow cycles realistic Q&As.
  const askCard = $(".an-ask", bento);
  if (askCard) {
    const qa = [
      {
        q: tr("What do I have today?", "¿Qué tengo hoy?", "Què tinc avui?"),
        a: tr("Three things today. <b>Design review</b> at 3:00 PM in Studio — that's in 12 minutes, on Google Meet. Then the <b>final hand-off</b> at 4:00, and <b>climbing with Marta</b> at 6:30.",
          "Tres cosas hoy. <b>Revisión de diseño</b> a las 15:00 en Estudio — en 12 minutos, por Google Meet. Después la <b>entrega final</b> a las 16:00 y <b>escalada con Marta</b> a las 18:30.",
          "Tres coses avui. <b>Revisió de disseny</b> a les 15:00 a l’Estudi — d’aquí a 12 minuts, per Google Meet. Després l’<b>entrega final</b> a les 16:00 i <b>escalada amb la Marta</b> a les 18:30."),
      },
      {
        q: tr("What's up on my shelf?", "¿Qué tengo en el Altillo?", "Què tinc al Prestatge?"),
        a: tr("Four items ready to drag: <b>Screen…10.24.12</b>, <b>Invoice-0925.pdf</b>, a note for Marta and <b>brand-kit.zip</b>.",
          "Cuatro elementos listos para arrastrar: <b>Screen…10.24.12</b>, <b>Invoice-0925.pdf</b>, una nota para Marta y <b>brand-kit.zip</b>.",
          "Quatre elements a punt per arrossegar: <b>Screen…10.24.12</b>, <b>Invoice-0925.pdf</b>, una nota per a la Marta i <b>brand-kit.zip</b>."),
      },
      {
        q: tr("How is my Claude quota?", "¿Cómo va mi cuota de Claude?", "Com va la meva quota de Claude?"),
        a: tr("Claude Max is at <b>85%</b> of its current session and refills in <b>1 h 11 min</b>. Codex is at 34% for the week.",
          "Claude Max está al <b>85%</b> de su sesión actual y se rellena en <b>1 h 11 min</b>. Codex está al 34% de la semana.",
          "Claude Max és al <b>85%</b> de la sessió actual i es reomple d’aquí a <b>1 h 11 min</b>. Codex és al 34% de la setmana."),
      },
    ];
    let qIdx = 0;
    const qSlip = $(".an-qslip", askCard);
    const ans = $(".an-answer", askCard);
    const prompt = $(".an-prompt", askCard);
    prompt?.addEventListener("click", () => {
      qIdx = (qIdx + 1) % qa.length;
      if (qSlip) qSlip.textContent = qa[qIdx].q;
      if (ans) ans.innerHTML = qa[qIdx].a;
    });
  }

  // 8. Drawer: clicking tucked menu bar icons switches the floating menu.
  const drawer = $(".an-drawer", bento);
  if (drawer) {
    const menus = [
      { left: "34px", icon: "an-i--cloud", title: "iCloud Drive", sub: tr("Up to date · 4.2 GB free", "Al día · 4,2 GB libres", "Al dia · 4,2 GB lliures"), items: [tr("Open iCloud Drive", "Abrir iCloud Drive", "Obre iCloud Drive"), tr("Pause syncing", "Pausar sincronización", "Pausa la sincronització")] },
      { left: "68px", icon: "an-i--shield", title: "VPN", sub: tr("Connected · altillo-mini", "Conectada · altillo-mini", "Connectada · altillo-mini"), items: [tr("Disconnect", "Desconectar", "Desconnecta"), "Exit node: none"] },
      { left: "102px", icon: "an-i--moon", title: tr("Focus", "Concentración", "Concentració"), sub: tr("Work · until 18:00", "Trabajo · hasta las 18:00", "Feina · fins a les 18:00"), items: [tr("Turn off Focus", "Desactivar", "Desactiva"), tr("Extend 1 hour", "Ampliar 1 hora", "Amplia 1 hora")] },
    ];
    const icons = $$(".an-drawer__icon", drawer);
    const menuEl = $(".an-menu", drawer);
    icons.forEach((ic, i) => {
      ic.addEventListener("click", () => {
        icons.forEach((n, j) => n.classList.toggle("is-open", j === i));
        const m = menus[i];
        if (menuEl && m) {
          menuEl.style.left = m.left;
          menuEl.innerHTML = `<div class="an-menu__head"><i class="an-i ${m.icon}"></i><div><b>${m.title}</b><small>${m.sub}</small></div></div><div class="an-menu__sep"></div><span class="an-menu__item">${m.items[0]}</span><span class="an-menu__item">${m.items[1]}</span>`;
        }
      });
    });
  }
}
mountBentoInteractions();
