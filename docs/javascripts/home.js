// Landing page behavior: the hero simulation, scroll reveals, and the copy button.
//
// The hero is a small deterministic simulation in the spirit of the library:
// six nodes hang from strings, exchange packets, drop some, and occasionally
// crash and restart. Every choice comes from a seeded PRNG and the world
// advances in fixed ticks, so "replay" plays out identically.
(function () {
  "use strict";

  var root = document.querySelector(".mh");
  if (!root) return;
  var reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  // Scroll reveal

  if (!reduceMotion && "IntersectionObserver" in window) {
    root.classList.add("mh--armed");
    var revealer = new IntersectionObserver(
      function (entries) {
        entries.forEach(function (entry) {
          if (!entry.isIntersecting) return;
          entry.target.classList.add("is-in");
          revealer.unobserve(entry.target);
        });
      },
      { rootMargin: "0px 0px -8% 0px", threshold: 0.1 }
    );
    root.querySelectorAll(".mh-reveal").forEach(function (el, i) {
      // Stagger siblings inside a grid so a row arrives left to right.
      if (el.parentElement.classList.contains("mh-grid")) {
        var index = Array.prototype.indexOf.call(el.parentElement.children, el);
        el.style.transitionDelay = (index % 3) * 70 + "ms";
      }
      revealer.observe(el);
    });
  }

  // Copy button

  var copy = root.querySelector(".mh-band__copy");
  if (copy && navigator.clipboard) {
    copy.addEventListener("click", function () {
      var text = root.querySelector(".mh-band__cmd").textContent;
      navigator.clipboard.writeText(text).then(function () {
        copy.textContent = "copied";
        setTimeout(function () {
          copy.textContent = "copy";
        }, 1400);
      });
    });
  } else if (copy) {
    copy.hidden = true;
  }

  // Hero simulation

  var hero = root.querySelector(".mh-hero");
  var canvas = root.querySelector(".mh-hero__stage");
  var readout = root.querySelector(".mh-hero__sim");
  var ctx = canvas && canvas.getContext && canvas.getContext("2d");
  if (!hero || !ctx) return;

  var DEFAULT_SEED = 12648430; // 0xC0FFEE, the seed used throughout the docs
  var TICK = 1 / 60;
  var NODES = 6;
  var CRASH_TICKS = 170;

  var CREAM = "255, 253, 244";
  var AMBER = "223, 155, 66";
  var RUST = "214, 90, 62";

  function mulberry32(a) {
    return function () {
      a |= 0;
      a = (a + 0x6d2b79f5) | 0;
      var t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  var sim;

  function reset(seed) {
    var rnd = mulberry32(seed);
    sim = { seed: seed, rnd: rnd, tick: 0, delivered: 0, dropped: 0, packets: [], nodes: [] };
    for (var i = 0; i < NODES; i++) {
      sim.nodes.push({
        jitter: rnd() - 0.5,
        length: rnd(),
        amplitude: 0.02 + rnd() * 0.035,
        frequency: 0.35 + rnd() * 0.4,
        phase: rnd() * Math.PI * 2,
        pulse: 0,
        down: 0,
      });
    }
  }

  // One fixed tick. Random draws never depend on layout or wall-clock time,
  // and each branch consumes a fixed number of draws.
  function step() {
    var s = sim;
    var i;
    s.tick++;

    for (i = 0; i < NODES; i++) {
      var n = s.nodes[i];
      n.pulse *= 0.94;
      if (n.down > 0 && --n.down === 0) n.pulse = 1;
    }

    var sendRoll = s.rnd();
    var from = Math.floor(s.rnd() * NODES);
    var to = (from + 1 + Math.floor(s.rnd() * (NODES - 1))) % NODES;
    var speed = 1 / (55 + s.rnd() * 50);
    var dropRoll = s.rnd();
    var dropAt = 0.25 + s.rnd() * 0.5;
    if (sendRoll < 0.035 && s.packets.length < 8 && s.nodes[from].down === 0) {
      s.packets.push({ from: from, to: to, at: 0, speed: speed, dropAt: dropRoll < 0.14 ? dropAt : -1, fade: 0 });
    }

    var crashRoll = s.rnd();
    var victim = Math.floor(s.rnd() * NODES);
    if (crashRoll < 0.0018 && s.nodes[victim].down === 0) s.nodes[victim].down = CRASH_TICKS;

    for (i = s.packets.length - 1; i >= 0; i--) {
      var p = s.packets[i];
      if (p.fade > 0) {
        p.fade -= 1 / 36;
        if (p.fade <= 0) s.packets.splice(i, 1);
        continue;
      }
      p.at += p.speed;
      if (p.dropAt > 0 && p.at >= p.dropAt) {
        p.at = p.dropAt;
        p.fade = 1;
        s.dropped++;
      } else if (p.at >= 1) {
        if (s.nodes[p.to].down > 0) {
          p.at = 1;
          p.fade = 1;
          s.dropped++;
        } else {
          s.nodes[p.to].pulse = 1;
          s.delivered++;
          s.packets.splice(i, 1);
        }
      }
    }
  }

  // Rendering. Layout is derived from the canvas size on every frame, so a
  // resize changes the picture but never the simulation.

  var width = 0;
  var height = 0;
  var WIDE_COLUMNS = [0.07, 0.16, 0.26, 0.74, 0.84, 0.93];

  function resize() {
    var rect = hero.getBoundingClientRect();
    var dpr = Math.min(window.devicePixelRatio || 1, 2);
    width = rect.width;
    height = rect.height;
    canvas.width = Math.round(width * dpr);
    canvas.height = Math.round(height * dpr);
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  }

  function place(i, time) {
    var n = sim.nodes[i];
    var wide = width >= 820;
    var size = wide ? 34 : 22;
    var anchor = wide
      ? (WIDE_COLUMNS[i] + n.jitter * 0.03) * width
      : ((i + 0.5) / NODES + n.jitter * 0.05) * width;
    var length = wide ? height * (0.26 + n.length * 0.42) : 34 + n.length * 52;
    var angle = n.amplitude * Math.sin(time * n.frequency * Math.PI * 2 + n.phase);
    return {
      anchor: anchor,
      angle: angle,
      size: size,
      topX: anchor + Math.sin(angle) * length,
      topY: Math.cos(angle) * length,
      x: anchor + Math.sin(angle) * (length + size / 2),
      y: Math.cos(angle) * (length + size / 2),
    };
  }

  function roundedSquare(size, radius) {
    var h = size / 2;
    ctx.beginPath();
    ctx.moveTo(-h + radius, -h);
    ctx.arcTo(h, -h, h, h, radius);
    ctx.arcTo(h, h, -h, h, radius);
    ctx.arcTo(-h, h, -h, -h, radius);
    ctx.arcTo(-h, -h, h, -h, radius);
    ctx.closePath();
  }

  function draw() {
    var time = sim.tick * TICK;
    var at = [];
    var i;
    ctx.clearRect(0, 0, width, height);
    ctx.lineWidth = 1;

    for (i = 0; i < NODES; i++) at.push(place(i, time));

    for (i = 0; i < sim.packets.length; i++) {
      var p = sim.packets[i];
      var a = at[p.from];
      var b = at[p.to];
      var x = a.x + (b.x - a.x) * p.at;
      var y = a.y + (b.y - a.y) * p.at;
      var lost = p.fade > 0;
      var alpha = lost ? p.fade : 1;

      ctx.strokeStyle = "rgba(" + (lost ? RUST : AMBER) + ", " + 0.1 * alpha + ")";
      ctx.beginPath();
      ctx.moveTo(a.x, a.y);
      ctx.lineTo(x, y);
      ctx.stroke();

      ctx.fillStyle = "rgba(" + (lost ? RUST : AMBER) + ", " + 0.85 * alpha + ")";
      ctx.beginPath();
      ctx.arc(x, y, 3, 0, Math.PI * 2);
      ctx.fill();

      if (lost) {
        ctx.strokeStyle = "rgba(" + RUST + ", " + 0.6 * p.fade + ")";
        ctx.beginPath();
        ctx.arc(x, y, 4 + (1 - p.fade) * 12, 0, Math.PI * 2);
        ctx.stroke();
      }
    }

    for (i = 0; i < NODES; i++) {
      var n = sim.nodes[i];
      var pos = at[i];
      var down = n.down > 0;

      ctx.strokeStyle = "rgba(" + CREAM + ", 0.16)";
      ctx.beginPath();
      ctx.moveTo(pos.anchor, 0);
      ctx.lineTo(pos.topX, pos.topY);
      ctx.stroke();

      ctx.save();
      ctx.translate(pos.x, pos.y);
      ctx.rotate(-pos.angle);
      roundedSquare(pos.size, 5);
      ctx.fillStyle = "rgba(16, 18, 23, 1)";
      ctx.fill();
      if (down) {
        ctx.setLineDash([4, 4]);
        ctx.strokeStyle = "rgba(" + RUST + ", 0.75)";
      } else {
        ctx.fillStyle = "rgba(" + (n.pulse > 0.02 ? AMBER : CREAM) + ", " + (0.07 + 0.3 * n.pulse) + ")";
        ctx.fill();
        ctx.strokeStyle = "rgba(" + CREAM + ", " + (0.3 + 0.4 * n.pulse) + ")";
      }
      ctx.stroke();
      ctx.restore();
    }
  }

  var stateEl = readout && readout.querySelector(".mh-hero__sim-state");

  var countsEl = readout && readout.querySelector(".mh-hero__sim-counts");

  function report() {
    if (!stateEl || !countsEl) return;
    stateEl.textContent = "seed=" + sim.seed + " t=" + (sim.tick * TICK).toFixed(1) + "s";
    countsEl.textContent = " delivered=" + sim.delivered + " dropped=" + sim.dropped;
  }

  reset(DEFAULT_SEED);
  resize();
  window.addEventListener("resize", function () {
    resize();
    draw();
  });

  if (reduceMotion) {
    // A single still frame from a few seconds in; no motion, no controls.
    for (var k = 0; k < 400; k++) step();
    draw();
    return;
  }

  if (readout) {
    readout.hidden = false;
    readout.addEventListener("click", function (event) {
      var action = event.target.getAttribute("data-sim");
      if (action === "replay") reset(sim.seed);
      if (action === "reseed") reset(Math.floor(Math.random() * 0x7fffffff));
      report();
    });
  }

  var visible = true;
  var last = 0;
  var backlog = 0;
  var scheduled = false;

  function frame(now) {
    scheduled = false;
    if (!visible || document.hidden) return;
    backlog += Math.min((now - last) / 1000, 0.1);
    last = now;
    while (backlog >= TICK) {
      step();
      backlog -= TICK;
    }
    draw();
    if (sim.tick % 6 === 0) report();
    schedule();
  }

  function schedule() {
    if (scheduled) return;
    scheduled = true;
    requestAnimationFrame(frame);
  }

  function resume() {
    last = performance.now();
    schedule();
  }

  if ("IntersectionObserver" in window) {
    new IntersectionObserver(function (entries) {
      visible = entries[0].isIntersecting;
      if (visible) resume();
    }).observe(hero);
  }
  document.addEventListener("visibilitychange", function () {
    if (!document.hidden) resume();
  });

  report();
  resume();
})();
