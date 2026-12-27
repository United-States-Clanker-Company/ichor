// Coordinates follow the engraving. Only the sky and the high slopes need repainting.
(() => {
  const width = 2336, height = 940;
  const canvas = document.querySelector(".pass canvas");
  const button = document.querySelector(".motion");
  const motion = matchMedia("(min-width: 900px) and (min-aspect-ratio: 1/1) and (hover: hover) and (prefers-reduced-motion: no-preference)");
  const tau = 2 * Math.PI;
  const {sin, cos} = Math;
  const clamp = x => Math.max(0, Math.min(1, x));

  function surface(w, h) {
    const layer = document.createElement("canvas");
    layer.width = w;
    layer.height = h;
    return layer.getContext("2d");
  }

  // Continue the adjacent hatch marks underneath the printed silhouettes.
  function backdrop(image) {
    const plate = surface(width, height);
    plate.drawImage(image, 0, 0);
    function sky(x, y, rx, ry, dx, dy) {
      const patch = surface(2 * rx, 2 * ry);
      patch.drawImage(plate.canvas, rx - x - dx, ry - y - dy);
      patch.translate(rx, ry);
      patch.scale(rx, ry);
      const edge = patch.createRadialGradient(0, 0, .64, 0, 0, 1);
      edge.addColorStop(0, "black");
      edge.addColorStop(1, "transparent");
      patch.globalCompositeOperation = "destination-in";
      patch.fillStyle = edge;
      patch.fillRect(-1, -1, 2, 2);
      plate.drawImage(patch.canvas, x - rx, y - ry);
    }
    sky(514, 492, 22, 19, 37, 0);
    sky(595, 540, 32, 21, -43, 0);
    sky(679, 528, 55, 32, 0, 42);
    sky(589, 448, 80, 55, 55, 75);
    sky(1392, 269, 54, 36, -79, 0);
    sky(1528, 260, 45, 31, -58, 0);
    sky(1747, 231, 75, 40, 0, 65);
    return plate.canvas;
  }

  // Build a seamless bank of clouds once. The cuts bend along the contours
  // and catch light on their upper edges, like the lines in the print.
  function cloudBank() {
    const w = 2048, h = 288;
    const layer = surface(w, h);
    const pixels = layer.createImageData(w, h);
    const field = new Float32Array(w * h);
    const shadow = new Float32Array(w);
    let seed = 846;
    const random = () => (seed = Math.imul(16807, seed) >>> 0) / 4294967296;
    const smooth = x => x * x * (3 - 2 * x);
    const mix = (a, b, n) => a + (b - a) * n;
    for (let count = 8, weight = .66; count <= 512; count *= 2, weight *= .54) {
      const step = w / count;
      const grid = Float32Array.from({length: count * (Math.ceil(2 * h / step) + 1)}, random);
      for (let y = 0; y < h; y++) {
        const v = 2 * y / step;
        const row = Math.floor(v) * count, fy = smooth(v % 1);
        for (let x = 0; x < w; x++) {
          const u = x / step;
          const a = row + Math.floor(u), b = row + (Math.floor(u) + 1) % count;
          const fx = smooth(u % 1);
          field[y * w + x] += weight * (mix(mix(grid[a], grid[b], fx),
            mix(grid[a + count], grid[b + count], fx), fy) - .5);
        }
      }
    }
    for (let y = 0; y < h; y++) {
      for (let x = 0; x < w; x++) {
        const i = y * w + x;
        const n = field[i];
        const density = smooth(clamp((n + .07 - .36 * (2 * y / h - 1) ** 2) * 5))
          * clamp(Math.min(y, h - y) / 24);
        const rim = clamp((n - field[Math.max(0, i - 6 * w)]) * 7);
        const line = clamp((sin(y * 1.09 + n * 18) + .05) * 1.8);
        const light = (20 + 141 * rim + 30 * random()) * (.1 + .9 * line);
        pixels.data[4 * i] = 8 + light;
        pixels.data[4 * i + 1] = 11 + light;
        pixels.data[4 * i + 2] = 14 + .91 * light;
        pixels.data[4 * i + 3] = 225 * density;
        if (y >= 66 && y < 222) shadow[x] += density / 156;
      }
    }
    layer.putImageData(pixels, 0, 0);
    return {image: layer.canvas, shadow};
  }

  // The near bough crosses the moon. Leave the foreground trees, ridge and
  // castle in front of the moving sky.
  function foreground(plate) {
    const trees = surface(width, height);
    trees.drawImage(plate, 0, 0);
    const mask = trees.createLinearGradient(0, 0, width, 0);
    for (const [x, alpha] of [[255, 0], [365, 1], [745, 1], [1130, .2], [1500, .86], [1750, 1], [1930, 0]]) {
      mask.addColorStop(x / width, `rgba(0,0,0,${alpha})`);
    }
    trees.globalCompositeOperation = "destination-out";
    trees.fillStyle = mask;
    trees.fill(new Path2D(`
      M253 226 Q276 152 359 76 L475 0 H659 Q638 87 568 101
      L510 97 Q470 107 448 136 Q407 161 408 184 L396 239 L290 272 Z
      M479 244 Q479 181 534 166 L622 163 Q677 192 732 187 L795 211
      Q758 170 720 166 Q677 161 627 131 Q711 26 800 63 L935 104 L1018 0 H1930
      L1930 124 L1910 228 L1904 207 L1897 298 L1889 315 L1874 258 L1857 317
      L1853 400 L1841 409 L1837 369 L1831 410 L1815 419 L1814 382 L1797 326
      L1782 382 L1778 460 L1762 465 L1754 433 L1743 465 L1740 494
      L1612 506 L1556 697 L1460 793 L1160 824 L896 778 L705 629 L425 503
      L308 433 L457 327 L471 284 Q533 246 604 275 Q542 219 479 244 Z`));
    return trees.canvas;
  }

  function moonlight(ctx, clouds, drift) {
    const span = clouds.image.width;
    const offset = drift % span;
    // Integrate the very same clouds that are crossing the lunar disc.
    let cover = 0;
    for (let x = 378; x < 522; x++) cover += clouds.shadow[Math.floor(x - offset + span) % span] / 144;
    const clear = 1 - cover;
    ctx.save();
    ctx.globalCompositeOperation = "screen";
    const glow = ctx.createRadialGradient(450, 144, 62, 450, 144, 435);
    glow.addColorStop(0, "rgba(255,240,204,.26)");
    glow.addColorStop(.22, "rgba(250,235,209,.095)");
    glow.addColorStop(1, "transparent");
    ctx.globalAlpha = clear;
    ctx.fillStyle = glow;
    ctx.fillRect(0, 0, 885, 580);
    ctx.restore();
    ctx.save();
    function stream(x, y, scale, alpha) {
      ctx.globalAlpha = alpha;
      const length = span * scale;
      for (let left = x % length - length; left < width; left += length) {
        ctx.drawImage(clouds.image, left, y, length, clouds.image.height * scale);
      }
    }
    stream(860 + drift * .45, 125, 1.36, .58);
    stream(offset, 0, 1, .88);
    ctx.restore();
    return cover;
  }

  // Orbit centre, reach, climb, angular speed, starting angle and wingspan.
  const flock = [
    [615, 289, 310, 205, .68, 3.75, 99],
    [572, 382, 175, 122, .83, .25, 66],
    [689, 422, 189, 91, -.94, -1.18, 45],
    [1572, 300, 265, 143, -.64, 2.06, 109],
    [1620, 327, 162, 131, .86, 3.16, 62],
    [1410, 177, 209, 66, -.49, -.19, 46],
    [1470, 171, 187, 62, .54, .26, 34]
  ];

  function bats(ctx, time) {
    flock.forEach(([cx, cy, rx, ry, speed, start, size], i) => {
      const a = time * speed + start;
      const depth = cos(a);
      const x = cx + rx * sin(a) + 29 * sin(2.3 * a);
      const y = cy + ry * depth + 33 * sin(3 * a + i) + 14 * sin(5.7 * a);
      const scale = size * (1 + .31 * depth) / 100;
      const bank = -.57 * sin(a) + .19 * sin(3.9 * a);
      const beat = time * (3.5 + i * .21) * tau + i * 4;
      const glide = clamp(1.2 + .98 * sin(a * 4 + i));
      const stroke = sin(beat) * glide;
      ctx.save();
      ctx.translate(x, y + 2 * stroke);
      ctx.rotate(bank);
      ctx.scale(scale * (.74 + .26 * Math.abs(depth)), scale);
      ctx.fillStyle = i > 4 ? "#d5d3c3" : "#080b0d";
      ctx.beginPath();
      // The outer wing folds on the upstroke and trails the wrist.
      for (const side of [-1, 1]) {
        const wrist = -12 + 15 * stroke + side * bank * 4;
        const tip = -14 + 32 * sin(beat - .55) * glide + side * bank * 9;
        const span = side * (50 - 9 * stroke ** 2 - 5 * cos(beat) * glide);
        ctx.moveTo(0, -5);
        ctx.lineTo(side * 5, -10);
        ctx.lineTo(side * 5, -2);
        ctx.quadraticCurveTo(span * .34, wrist - 1, span * .54, wrist - 3);
        ctx.quadraticCurveTo(span * .72, wrist - 4, span, tip);
        ctx.quadraticCurveTo(span * .7, tip + 1, span * .65, wrist + 12);
        ctx.quadraticCurveTo(span * .48, wrist + 9, span * .39, wrist * .48 + 14);
        ctx.quadraticCurveTo(span * .25, wrist * .45 + 9, 0, 16);
      }
      ctx.fill();
      ctx.strokeStyle = "rgba(255,244,215,.22)";
      ctx.lineWidth = .85;
      ctx.stroke();
      ctx.restore();
    });
  }

  // Both the clouds and the leaves follow the same variable wind.
  const travel = t => 49 * t + 16 * sin(1.26 * t) + 8 * sin(1.78 * t) + 990;

  function wind(ctx, time, drift) {
    ctx.save();
    for (let i = 0; i < 24; i++) {
      const speed = 2.9 + i % 5 * .68;
      const phase = time * (1.33 + i % 5 * .17) + 7 * i;
      const x = (i * 997 + drift * speed) % (width + 600) - 100;
      const altitude = (p, u) => 322 + (i * 257 % 436) + 43 * sin(p) + 64 * sin(u / 154 + i);
      const y = altitude(phase, x);
      const curl = sin(phase * 2.17);
      ctx.globalAlpha = clamp((Math.abs(x - width / 2) - 215) / 245);
      if (i % 3 === 1) {
        // Trace the air behind a tumbling leaf with three tapering strokes.
        const ink = ctx.createLinearGradient(x - (drift - travel(time - 1)) * speed, 0, x, 0);
        ink.addColorStop(0, "transparent");
        ink.addColorStop(.63, "rgba(250,238,214,.46)");
        ink.addColorStop(1, "transparent");
        ctx.strokeStyle = ink;
        for (let line = 0; line < 3; line++) {
          ctx.beginPath();
          for (let step = 0; step <= 20; step++) {
            const age = step / 20;
            const px = x - (drift - travel(time - age)) * speed;
            const py = altitude(phase - age * (1.33 + i % 5 * .17), px);
            ctx.lineTo(px, py + line * 7 * sin(age * 2.3));
          }
          ctx.lineWidth = 1.8 - line * .54;
          ctx.stroke();
        }
      }
      ctx.save();
      ctx.translate(x, y);
      ctx.rotate(.67 * cos(phase) + curl * .53);
      ctx.scale(.38 + .27 * (i % 4), curl);
      ctx.fillStyle = i % 3 ? "rgba(232,225,201,.67)" : "#070a0c";
      ctx.beginPath();
      ctx.moveTo(-10, 0);
      ctx.quadraticCurveTo(1, -6, 11, 0);
      ctx.quadraticCurveTo(0, 4, -10, 0);
      ctx.fill();
      ctx.restore();
    }
    ctx.restore();
  }

  let paint, frame, last, elapsed = 0, paused = false;
  function animate(now) {
    frame = requestAnimationFrame(animate);
    if (last && now - last < 1000 / 30 - 1) return;
    if (last) elapsed += Math.min(now - last, 100) / 1000;
    last = now;
    paint(elapsed);
  }

  function playback() {
    cancelAnimationFrame(frame);
    last = 0;
    const active = motion.matches && !!paint;
    canvas.hidden = button.hidden = !active;
    button.title = paused ? "Play animation" : "Pause animation";
    button.setAttribute("aria-label", button.title);
    button.querySelector("path").setAttribute("d", paused ? "M4 2L14 8L4 14Z" : "M4 2H7V14H4ZM9 2H12V14H9Z");
    if (active && !paused && !document.hidden) frame = requestAnimationFrame(animate);
  }

  const image = new Image();
  image.onload = () => {
    const ctx = canvas.getContext("2d");
    if (!ctx || !motion.matches) return;
    canvas.width = width;
    canvas.height = height;
    const plate = backdrop(image);
    const trees = foreground(plate);
    const clouds = cloudBank();
    paint = time => {
      const drift = travel(time);
      ctx.drawImage(plate, 0, 0);
      const cover = moonlight(ctx, clouds, drift);
      bats(ctx, time);
      ctx.drawImage(trees, 0, 0);
      ctx.fillStyle = `rgba(2, 6, 12, ${.36 * cover})`;
      ctx.fillRect(0, 0, width, height);
      wind(ctx, time, drift);
    };
    playback();
  };

  function update() {
    if (motion.matches && !paint) image.src = "Pass.jpg";
    playback();
  }
  button.addEventListener("click", () => { paused = !paused; playback(); });
  document.addEventListener("visibilitychange", playback);
  motion.addEventListener("change", update);
  update();
})();
