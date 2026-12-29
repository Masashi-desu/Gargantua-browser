function smoothstep(from, to, value) {
  const t = Math.max(0, Math.min(1, (value - from) / (to - from)));
  return t * t * (3 - 2 * t);
}

function mix(from, to, t) {
  return from + (to - from) * t;
}

// Reserve the complete section including its spacing. The shadow can occupy
// only the surplus. The outer field can extend into empty space beside text.
function readingLimit(width, radius, space, boxes) {
  let limit = space - radius;
  for (const { left, right, top, reach } of boxes) {
    const dx = Math.max(0, left - width / 2, width / 2 - right);
    const field = radius * reach;
    if (dx < field) limit = Math.min(limit, top - Math.sqrt(field ** 2 - dx ** 2));
  }
  return limit;
}

// All sections share the same shadow radius and viewport. Their highest
// required position is therefore the minimum y, independent of scrolling.
function readingPin(sections) {
  return {
    y: Math.min(0, ...sections.map(section => section.limit)),
    release: Math.max(...sections.map(section => section.end)),
  };
}

// All positions are in CSS pixels.
function projectLens({ x, y, width, height, radius: initialRadius, pin, bonus }, scroll, viewportHeight = height, view = 0) {
  const stacked = x < width * 0.6;
  const distance = y / (stacked ? 0.29 : 0.66);
  const travel = Math.min(scroll, distance);
  const climb = travel / distance;
  // Pull back a little to keep both arcs in frame on wide displays.
  const finalRadius = initialRadius * (stacked ? 1 : 0.9);
  let radius = mix(initialRadius, finalRadius, smoothstep(0, height * 0.29, travel));
  // Shift the entire lens, leaving the disc and its surroundings unclipped.
  const stopY = pin?.y ?? 0;
  let cx = x, sweep = 0, cy;
  if (stacked) {
    // Slow the initial climb so both branches of the image fit on screen.
    const settle = smoothstep(0.48, 1, climb);
    cy = y * (1 - 0.125 * smoothstep(0, 0.4, climb) - 0.875 * settle) + stopY * settle;
  } else {
    // A cubic Bézier starts diagonally and turns vertical at the pin.
    // Control points are fractions of the leftward and upward travel.
    const t = smoothstep(0, 1, climb);
    const first = 3 * t * (1 - t) ** 2, second = 3 * t ** 2 * (1 - t);
    sweep = 0.75 * first + second + t ** 3;
    const rise = 0.2 * first + 0.36 * second + t ** 3;
    cx = mix(x, width / 2, sweep);
    cy = y * (1 - rise) + stopY * rise;
  }
  // The same lens leaves the pin along an arc and then travels with the
  // bonus section. On tall screens the footer can stop the scroll early.
  let arrival = 0;
  if (bonus) {
    const targetY = viewportHeight * (bonus.x < width * 0.6 ? 0.34 : 0.54);
    const end = Math.floor(Math.min(bonus.bottom - viewportHeight, bonus.y - targetY));
    const release = Math.min(pin?.release ?? 0, end - 1);
    const start = Math.max(release, end - Math.min(630, viewportHeight * 0.72, end * 0.5));
    arrival = smoothstep(start, end, scroll);
    cx = mix(cx, bonus.x, arrival + 0.65 * arrival * (1 - arrival));
    cy = mix(cy, bonus.y - scroll, arrival);
    radius = mix(radius, bonus.radius, arrival);
  }
  // Use the projected position at the actual click, even mid-descent.
  cx = mix(cx, width / 2, view);
  cy = mix(cy, viewportHeight * (stacked ? 0.46 : 0.5), view);
  radius = mix(radius, Math.min(width * (stacked ? 0.29 : 0.22), viewportHeight * 0.21), view);
  // Only the lens stops. The sky stays in document coordinates so even
  // after the pin each scroll delta still moves the source behind the lens.
  return { cx, cy, dx: cx - x, dy: scroll + cy - y, radius, stacked, sweep, arrival };
}

// In the front plane, tip a strip around the same 12° axis as the disc.
// At the axis its projected height tends to sin(tilt), as an edge-on disc
// does. Blend it back to a face-on sheet beyond the shadow.
function lensMatrix(dx, dy, radius, strength, tilt = 3.2) {
  const c = 0.978148, s = 0.207912;
  const x = (c * dx - s * dy) / radius;
  const y = (s * dx + c * dy) / radius;
  const f = 1 - x * x - y * y;
  if (f <= 0) return null;
  const stretch = strength * 0.27;
  const flatten = strength * (1 - Math.sin(tilt * Math.PI / 180));
  // The Jacobian in disc coordinates, rotated back into the page.
  const xx = 1 + stretch * f * (f - 4 * x * x);
  const xy = -4 * stretch * f * x * y;
  const yx = 4 * flatten * f * x * y;
  const yy = 1 - flatten * f * (f - 4 * y * y);
  const a = xx * c * c + yy * s * s + (xy + yx) * s * c;
  const b = (yy - xx) * s * c + yx * c * c - xy * s * s;
  const k = (yy - xx) * s * c + xy * c * c - yx * s * s;
  const d = xx * s * s + yy * c * c - (xy + yx) * s * c;
  const tx = radius * f * f * (c * stretch * x - s * flatten * y);
  const ty = radius * f * f * (-s * stretch * x - c * flatten * y);
  return [a, b, k, d, tx, ty];
}

function startPage() {
  const stage = document.querySelector(".stage");
  const sky = stage.querySelector(".sky");
  const anchor = stage.querySelector(".anchor");
  const canvas = stage.querySelector("canvas");
  const expand = document.getElementById("expand");
  const bonusArt = document.querySelector(".bonus-art");
  const sections = document.querySelectorAll("#features, #platforms");
  const viewer = document.getElementById("viewer");
  const angle = viewer.querySelector(".angle");
  const tilt = document.getElementById("tilt");
  const intro = document.querySelector(".intro");
  const wordmark = document.getElementById("name");
  const lead = intro.querySelector(".lead");
  const label = intro.querySelector(".eyebrow");
  const actions = intro.querySelector(".actions");
  const headings = document.querySelectorAll(".section h2, .section h3");
  const paragraphs = [lead, ...document.querySelectorAll(".section p:not(.eyebrow)")];
  const preview = document.querySelector(".browser");
  const still = anchor.querySelector("img");
  const curves = sky.querySelector(".curves path");
  const reduced = matchMedia("(prefers-reduced-motion: reduce)");
  const framePeriod = 1000 / 30;
  const discTilt = 3.2;
  const bonusTilt = Number(tilt.defaultValue);
  const pageReach = 2.15;
  const rearReach = 2.64;
  const imageReach = 2.68;

  let draw;
  let frame, previous;
  let seconds = 0;
  let geometry;
  let slowFrames = 0;
  let quality = 1;
  let scrollChanged = true;
  let view = 0, direction = 0;
  let returnPosition;
  let projection;
  let previewBox;
  let titleItems = [], labelItems = [], actionItems = [], pageItems = [], sources = [];
  const text = {
    boxes: new Float32Array(4 * paragraphs.length),
    slots: new Float32Array(4 * paragraphs.length),
    weights: new Float32Array(paragraphs.length),
    previewRect: new Float32Array(4), previewWeight: 0,
    count: 0, firstBody: 0, focus: 0, pinned: 0,
  };
  let rules = [];

  const tracking = () => !reduced.matches;
  const zoom = () => reduced.matches && viewer.open ? 1 : smoothstep(0, 1, view);

  function prepareCopy() {
    // Keep the original text intact for selection, search and screen readers.
    for (const line of [wordmark, ...headings, ...paragraphs]) {
      const original = document.createElement("span");
      original.className = "original";
      original.append(...line.childNodes);
      line.append(original);
      if (line.matches("p")) continue;
      const layer = document.createElement("span");
      layer.className = "lensed";
      layer.setAttribute("aria-hidden", "true");
      line.append(layer);
    }
  }

  // Measure the browser's actual line breaks and kerning only at layout time.
  // The decorative layer never determines the size or wrapping of a paragraph.
  function measureText(line) {
    const box = line.getBoundingClientRect();
    const range = document.createRange();
    const marks = [];
    for (const node of line.querySelector(".original").childNodes) {
      if (node.nodeType !== Node.TEXT_NODE) continue;
      let index = 0;
      for (const letter of node.data) {
        const start = index;
        index += letter.length;
        if (!letter.trim()) continue;
        range.setStart(node, start);
        range.setEnd(node, index);
        const rect = range.getBoundingClientRect();
        const left = rect.left - box.left;
        const top = rect.top - box.top;
        if (line.matches("p")) {
          marks.push({ letter, left, middle: top + rect.height / 2 });
        } else {
          const el = document.createElement("span");
          el.dataset.letter = letter;
          el.style.left = left + "px";
          el.style.top = top + "px";
          el.style.lineHeight = rect.height + "px";
          marks.push({ el, x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 + scrollY });
        }
      }
    }
    return {
      line, marks, strength: line === wordmark ? 0.81 : 0.73,
      left: box.left, top: box.top + scrollY, bottom: box.bottom + scrollY,
      width: box.width, height: box.height,
    };
  }

  // Rasterize the actual laid-out paragraphs together once per layout. Both
  // images of a paragraph sample one atlas slot. No pixels move via the CPU
  // while scrolling, and the original HTML remains selectable.
  function makeAtlas() {
    const pad = 6;
    const width = Math.ceil(Math.max(...sources.map(item => item.width))) + 2 * pad;
    const height = sources.reduce((h, item) => h + Math.ceil(item.height) + 2 * pad, 0);
    const factor = Math.min(3, 2048 / Math.max(width, height));
    const atlas = document.createElement("canvas");
    atlas.width = Math.ceil(width * factor);
    atlas.height = Math.ceil(height * factor);
    const ctx = atlas.getContext("2d");
    if (!ctx) return false;
    ctx.scale(factor, factor);
    ctx.fillStyle = "white";
    ctx.textBaseline = "middle";
    let row = 0;
    for (const item of sources) {
      const style = getComputedStyle(item.line);
      ctx.font = style.fontWeight + " " + style.fontSize + " " + style.fontFamily;
      for (const { letter, left, middle } of item.marks) {
        ctx.fillText(letter, pad + left, row + pad + middle);
      }
      const u = factor / atlas.width, v = factor / atlas.height;
      item.uv = [pad * u, (row + pad) * v, item.width * u, item.height * v];
      row += Math.ceil(item.height) + 2 * pad;
    }
    draw.setAtlas(atlas);
    return true;
  }

  function projectCopy(cx, cy, radius, moveX, moveY, progress, stacked) {
    text.firstBody = text.count = 0;
    for (const item of sources) {
      const hero = item.line === lead;
      let left = item.left - cx, top = item.top - cy, width = item.width, height = item.height;
      if (hero) {
        // Let the title pass in front while the two lines come into
        // alignment behind it. Allow for the radial compression of the type.
        const align = smoothstep(0.04, 0.32, progress) * (1 - smoothstep(0.46, 0.78, progress));
        const x = -width / 2 + (stacked ? 0 : 0.13 * radius);
        const y = radius * (0.92 - 0.28 * smoothstep(0.21, 0.43, progress)
          - 1.6 * smoothstep(0.43, 0.7, progress)) - height / 2;
        const dx = align * (x - left - moveX);
        const dy = align * (y - top - moveY);
        const sx = 1 - align * (stacked ? 0.28 : 0.4);
        const sy = 1 + align * (stacked ? 0.8 : 1.75);
        lead.style.transform = `translate(${dx}px, ${dy}px) scale(${sx}, ${sy})`;
        left += moveX + dx - (sx - 1) * width / 2;
        top += moveY + dy - (sy - 1) * height / 2;
        width *= sx;
        height *= sy;
      }
      const distance = Math.hypot(Math.max(0, left, -left - width),
        Math.max(0, top, -top - height)) / radius;
      const reach = hero ? 3.3 : 2.34;
      const weight = smoothstep(0, 0.45, text.focus) * (1 - smoothstep(reach, reach + 0.3, distance))
        * (hero ? 1 : pageVisibility(projection.cy + top + height));
      item.line.classList.toggle("projected", weight > 0);
      if (!weight) continue;
      const exit = hero ? smoothstep(0.53, 0.8, progress) : smoothstep(0, 0.9, -(top + height) / radius);
      if (hero) {
        lead.style.setProperty("--original", 1 - weight);
        if (exit === 1) continue;
        text.firstBody = 1;
      } else {
        // Only replace the pixels inside the optical field. The rest
        // of the article keeps the native font rendering.
        item.line.style.setProperty("--field", `${radius}px at ${-left}px ${-top}px`);
      }
      const index = 4 * text.count;
      text.weights[text.count++] = weight * (1 - exit);
      text.boxes.set([left / radius, top / radius, width / radius, height / radius], index);
      text.slots.set(item.uv, index);
    }
  }

  function measureBlock(el, strength) {
    const box = el.getBoundingClientRect();
    const x = box.left + parseFloat(getComputedStyle(el).transformOrigin);
    const y = box.top + box.height / 2 + scrollY;
    return { marks: [{ el, x, y }], strength, top: box.top + scrollY, bottom: box.bottom + scrollY };
  }

  function measureContent() {
    titleItems = [measureText(wordmark)];
    labelItems = [measureBlock(label, 0.13)];
    sources = Array.from(paragraphs, measureText);
    actionItems = Array.from(actions.children, el => measureBlock(el, 0.13));

    pageItems = Array.from(headings, measureText);
    for (const el of document.querySelectorAll(".section .eyebrow, footer a")) pageItems.push(measureBlock(el, 0.19));
    for (const el of document.querySelectorAll(".guides a, #expand")) pageItems.push(measureBlock(el, 0.13));
    pageItems.push(measureBlock(document.querySelector(".scroll"), 0.09));

    rules = Array.from(document.querySelectorAll(".section, footer, .points article:not(:last-child)"), el => {
      const box = el.getBoundingClientRect();
      const y = el.matches("article") ? box.bottom - 0.5 : box.top + 0.5;
      return { el, left: box.left, right: box.right, y: y + scrollY };
    });

    if (!makeAtlas()) sources = [];
    measurePreview();
    for (const { line, marks } of [...titleItems, ...pageItems]) {
      if (line) line.querySelector(".lensed").replaceChildren(...marks.map(mark => mark.el));
    }
  }

  // Build a texture from the laid-out browser mockup. The HTML remains the
  // source for positions, labels and colors, including the compact layout.
  function measurePreview() {
    previewBox = null;
    if (!still.complete) return;
    const box = preview.getBoundingClientRect();
    const pad = 2;
    const width = box.width + 2 * pad, height = box.height + 2 * pad;
    const factor = Math.min(2.5, 2048 / width);
    const art = document.createElement("canvas");
    art.width = Math.ceil(width * factor);
    art.height = Math.ceil(height * factor);
    const ctx = art.getContext("2d");
    if (!ctx?.roundRect) return;
    ctx.scale(art.width / width, art.height / height);
    ctx.translate(pad, pad);
    function rect(node) {
      const r = node.getBoundingClientRect();
      return { x: r.left - box.left, y: r.top - box.top, w: r.width, h: r.height };
    }
    function panel(node, radii) {
      const { x, y, w, h } = rect(node);
      ctx.fillStyle = getComputedStyle(node).backgroundColor;
      ctx.beginPath();
      ctx.roundRect(x, y, w, h, radii);
      ctx.fill();
    }
    const border = getComputedStyle(preview);
    const corner = parseFloat(border.borderRadius);
    panel(preview, corner);
    ctx.clip();
    const tab = preview.querySelector(".tab");
    const address = preview.querySelector(".address");
    panel(preview.querySelector(".tabbar"), 0);
    const r = parseFloat(getComputedStyle(tab).borderTopLeftRadius);
    panel(tab, [r, r, 0, 0]);
    panel(address, parseFloat(getComputedStyle(address).borderRadius));
    const lamp = rect(preview.querySelector(".tabbar i"));
    const fontSize = parseFloat(border.fontSize);
    for (const [i, color] of ["#fc5c55", "#ffbd43", "#2ac942"].entries()) {
      ctx.fillStyle = color;
      ctx.beginPath();
      ctx.arc(lamp.x + lamp.w / 2 + (i - 1) * 1.45 * fontSize, lamp.y + lamp.h / 2, lamp.w / 2, 0, 2 * Math.PI);
      ctx.fill();
    }
    const profile = rect(preview.querySelector(".profile"));
    ctx.fillStyle = border.getPropertyValue("--tint");
    ctx.beginPath();
    ctx.arc(profile.x + fontSize * 0.325, profile.y + profile.h / 2, fontSize * 0.325, 0, 2 * Math.PI);
    ctx.fill();
    // The inline tab mark also works when a file: image would taint the canvas.
    for (const symbol of preview.querySelectorAll("#tab-mark, .toolbar svg")) {
      const bounds = rect(symbol), vb = symbol.viewBox.baseVal;
      const scale = Math.min(bounds.w / vb.width, bounds.h / vb.height);
      const path = symbol.querySelector("path");
      const style = getComputedStyle(path);
      ctx.save();
      ctx.translate(bounds.x + bounds.w / 2, bounds.y + bounds.h / 2);
      ctx.scale(scale, scale);
      ctx.translate(-vb.width / 2, -vb.height / 2);
      ctx.strokeStyle = style.stroke;
      ctx.lineWidth = parseFloat(style.strokeWidth);
      ctx.lineCap = ctx.lineJoin = "round";
      const outline = new Path2D(path.getAttribute("d"));
      if (style.fill !== "none") {
        ctx.fillStyle = style.fill;
        ctx.fill(outline);
      }
      ctx.stroke(outline);
      ctx.restore();
    }

    const { x, y, w, h } = rect(preview.querySelector(".preview"));
    if (location.protocol !== "file:" && still.naturalWidth) {
      const imageWidth = w * 1.43, imageHeight = imageWidth * still.naturalHeight / still.naturalWidth;
      ctx.save();
      ctx.beginPath();
      ctx.rect(x, y, w, h);
      ctx.clip();
      ctx.drawImage(still, x + (w - imageWidth) * 0.06, y + (h - imageHeight) / 2, imageWidth, imageHeight);
      ctx.restore();
    } else {
      // Local file images cannot safely be uploaded to WebGL. Render the
      // same view directly into the source texture before the main draw.
      const size = Math.min(canvas.width / w, canvas.height / h);
      draw(w * size * 0.6892, h * size / 2, w * size * 0.143, discTilt, 0);
      ctx.drawImage(canvas, 0, 0, w * size, h * size, x, y, w, h);
    }
    const tint = ctx.createLinearGradient(x, y, x + w, y);
    tint.addColorStop(0.25, "#050609a8");
    tint.addColorStop(0.6, "transparent");
    ctx.fillStyle = tint;
    ctx.fillRect(x, y, w, h);
    const range = document.createRange();
    for (const span of preview.querySelectorAll("span")) {
      range.selectNodeContents(span.lastChild);
      const pos = rect(range), style = getComputedStyle(span);
      ctx.font = style.fontWeight + " " + style.fontSize + " " + style.fontFamily;
      ctx.letterSpacing = style.letterSpacing === "normal" ? "0px" : style.letterSpacing;
      ctx.fillStyle = style.color;
      const label = span.lastChild.textContent;
      const metrics = ctx.measureText(label);
      ctx.fillText(label, pos.x, pos.y + metrics.fontBoundingBoxAscent, pos.w);
    }
    ctx.beginPath();
    ctx.roundRect(0.5, 0.5, box.width - 1, box.height - 1, corner);
    ctx.strokeStyle = border.borderColor;
    ctx.stroke();
    try {
      draw.setPreview(art);
    } catch (error) {
      // If the browser blocks image uploads, leave the HTML preview intact.
      if (error.name === "SecurityError") return;
      throw error;
    }
    previewBox = { left: box.left - pad, top: box.top - pad + scrollY, width, height, pad };
  }

  // Fade out secondary images after they leave the viewport.
  function pageVisibility(bottom) {
    return 1 - smoothstep(0, 20, -bottom);
  }

  function projectPreview(cx, cy, radius) {
    text.previewWeight = 0;
    if (!previewBox) return;
    const { left, top, width, height, pad } = previewBox;
    const x = cx - left, y = cy - top;
    const distance = Math.hypot(Math.max(0, -x, x - width), Math.max(0, -y, y - height)) / radius;
    const weight = (1 - smoothstep(rearReach, imageReach, distance))
      * (1 - smoothstep(0, 0.9, (y - height) / radius)) * pageVisibility(projection.cy - y + height);
    preview.classList.toggle("warped", weight > 0);
    if (!weight) return;
    preview.style.setProperty("--field", `${radius}px at ${x - pad}px ${y - pad}px`);
    text.previewRect.set([-x / radius, -y / radius, width / radius, height / radius]);
    text.previewWeight = weight;
  }

  function bendRules(cx, cy, radius, scroll) {
    // Replace just the dividers crossing the lens with curved paths.
    let path = "";
    for (const { el, left, right, y } of rules) {
      const active = y >= scroll - radius * 0.04 && Math.abs(y - cy) < radius && left < cx + radius && right > cx - radius;
      el.classList.toggle("curved", active);
      if (!active) continue;
      const dy = y - cy;
      for (let i = 0; i <= 72; i++) {
        const x = left + (right - left) * i / 72;
        const matrix = lensMatrix(x - cx, dy, radius, 0.23, discTilt);
        path += `${i ? "L" : "M"}${x + (matrix?.[4] ?? 0)} ${y - scroll + (matrix?.[5] ?? 0)}`;
      }
    }
    curves.setAttribute("d", path);
  }

  function bend(items, cx, cy, radius, amount, viewportTop = 0) {
    const start = Math.max(cy - radius, viewportTop);
    for (const item of items) {
      const near = amount > 0 && item.bottom > start && item.top < cy + radius;
      if (!near && !item.active) continue;
      let active = false;
      for (const { el, x, y } of item.marks) {
        const matrix = near && lensMatrix(x - cx, y - cy, radius, amount * item.strength, discTilt);
        if (matrix || el.style.transform) el.style.transform = matrix ? `matrix(${matrix})` : "";
        if (matrix) active = true;
      }
      if (item.line && !!item.active !== active) item.line.classList.toggle("bending", active);
      item.active = active;
    }
  }

  function resetContent() {
    bendRules(0, 0, 0, 0);
    preview.classList.remove("warped");
    preview.style.removeProperty("--field");
    text.previewWeight = 0;
    text.count = text.focus = text.pinned = 0;
    for (const item of sources) {
      item.line.classList.remove("projected");
      item.line.style.removeProperty("--field");
    }
    lead.style.removeProperty("--original");
    wordmark.style.removeProperty("transform");
    label.style.removeProperty("translate");
    for (const items of [titleItems, labelItems, actionItems, pageItems]) bend(items, 0, 0, 0, 0);
    lead.style.removeProperty("transform");
    actions.style.removeProperty("transform");
    intro.classList.remove("bending");
    intro.style.removeProperty("transform");
    intro.style.removeProperty("--shade");
    sky.style.removeProperty("--focus");
  }

  function measureSections(width, radius) {
    // Measure the browser's actual wrapping, including padding, margins
    // and dividers. Only tighten spacing if the normal layout overflows.
    return Array.from(sections, section => {
      const inner = section.querySelector(".section-inner");
      section.classList.remove("trim", "compact");
      const style = getComputedStyle(inner);
      const border = parseFloat(getComputedStyle(section).borderTopWidth);
      const outerHeight = () => inner.getBoundingClientRect().height + border
        + parseFloat(style.marginTop) + parseFloat(style.marginBottom);
      if (outerHeight() > innerHeight) section.classList.add("trim");
      if (outerHeight() > innerHeight) section.classList.add("compact");
      const space = Math.max(0, innerHeight - outerHeight());
      section.style.setProperty("--room", Math.min(space, pageReach * radius) + "px");
      const bounds = section.getBoundingClientRect(), content = inner.getBoundingClientRect();
      const top = scrollY + bounds.top;
      const headroom = Math.max(0, content.top - parseFloat(style.marginTop) - bounds.top - border);
      const boxes = [];
      for (const el of inner.querySelectorAll(".eyebrow, h2 .original, h3 .original, .guides a, .browser, p:not(.eyebrow)")) {
        const reach = el === preview ? imageReach : el.matches("p:not(.eyebrow)") ? rearReach : pageReach;
        for (const rect of el.getClientRects()) {
          boxes.push({ left: rect.left, right: rect.right, top: rect.top - bounds.top - 4, reach });
        }
      }
      return {
        end: top + headroom,
        limit: readingLimit(width, radius, headroom, boxes),
      };
    });
  }

  function resize() {
    resetContent();
    stage.classList.toggle("tracking", tracking());
    document.body.classList.toggle("section-fit", tracking());
    const box = sky.getBoundingClientRect();
    const pin = anchor.getBoundingClientRect();
    const left = intro.offsetLeft, textWidth = intro.offsetWidth;
    const sweepX = box.width * 0.55 - left - textWidth / 2;
    const buttons = actions.getBoundingClientRect();
    const clearance = buttons.top - wordmark.getBoundingClientRect().bottom - 24;
    const room = Math.max(0, stage.getBoundingClientRect().bottom - buttons.bottom - 18 - pin.width * 0.07);
    // Cap the total pixel count, including on high-density phone screens.
    const budget = box.width <= 760 ? 630000 : 1600000;
    const ratio = Math.min(devicePixelRatio, Math.sqrt(budget / (box.width * box.height))) * quality;
    canvas.width = Math.round(box.width * ratio);
    canvas.height = Math.round(box.height * ratio);
    // Use the rounded buffer dimensions to keep the shadow edge in CSS pixels.
    geometry = {
      x: pin.x - box.x, y: pin.y - box.y, radius: pin.width,
      ratioX: canvas.width / box.width, ratioY: canvas.height / box.height,
      width: box.width, height: stage.offsetHeight,
      sweepX, clearance, room,
    };
    if (tracking()) {
      // The sliding controls must not affect measurement on rotation.
      const leave = document.body.style.getPropertyValue("--leave");
      if (leave) document.body.style.setProperty("--leave", 0);
      const pinnedRadius = pin.width * (geometry.x < box.width * 0.6 ? 1 : 0.9);
      geometry.pin = readingPin(measureSections(box.width, pinnedRadius));
      const art = bonusArt.getBoundingClientRect();
      geometry.bonus = {
        x: art.left + art.width / 2, y: art.top + art.height / 2 + scrollY,
        // Match the fallback's framing (178px shadow at 1440 × 900).
        radius: 178 * Math.min(art.width / 1440, art.height / 900),
        bottom: document.body.offsetHeight,
      };
      measureContent();
      if (leave) document.body.style.setProperty("--leave", leave);
    }
    scrollChanged = true;
  }

  function positionLens() {
    const { height, sweepX, clearance, room } = geometry;
    const scroll = tracking() ? Math.max(0, scrollY) : 0;
    projection = projectLens(geometry, scroll, innerHeight, zoom());
    const { cx, cy, radius, stacked, sweep, arrival } = projection;
    const progress = Math.min(1, scroll / height);
    scrollChanged = false;
    if (scroll === 0 || arrival === 1 || view === 1) {
      if (intro.classList.contains("bending")) resetContent();
      sky.style.setProperty("--focus", scroll === 0 && !viewer.open ? 0 : 1);
      return;
    }
    // The canvas stays in viewport space. All measured content remains in
    // document space, so it keeps moving through the lens after the pin.
    const centerY = cy + scroll;
    const moveX = stacked ? 0 : sweepX * sweep;
    const moveY = stacked ? 0 : Math.min(room, height * 0.08) * Math.sin(progress * Math.PI);
    const reading = 1 - smoothstep(0.5, 1, Math.max(arrival, view));
    const strength = Math.min(1, progress * (stacked ? 5 : 3.8)) * reading;
    intro.style.transform = `translate3d(${moveX}px, ${moveY}px, 0)`;
    intro.style.setProperty("--shade", strength);
    intro.classList.add("bending");
    // Separate the foreground controls from the tipped wordmark.
    const arc = radius * Math.sin(Math.PI * Math.min(1, progress / 0.88)) ** 2;
    const title = titleItems[0];
    const distance = centerY - moveY - (title.top + title.height / 2);
    const target = stacked ? 0 : distance * smoothstep(0.1, 0.34, progress) * (1 - smoothstep(0.38, 0.68, progress));
    // The letters regain height when they leave the disc, particularly
    // where the projection turns the baseline down towards the button.
    const unfolding = radius * smoothstep(0.35, 0.45, progress);
    const allowance = clearance - 0.34 * unfolding;
    const gap = stacked ? -0.24 * arc : Math.min(Math.max(0.86 * arc, target - allowance), room - moveY);
    const front = stacked ? 0 : Math.min(target, gap + allowance);
    const caption = stacked ? -0.28 * radius * smoothstep(0, 0.17, progress) : 0.87 * front - 0.14 * unfolding;
    actions.style.transform = `translateY(${gap}px)`;
    wordmark.style.transform = `translateY(${front}px)`;
    bend(titleItems, cx - moveX, centerY - moveY - front, 1.85 * radius, strength);
    label.style.translate = `0 ${caption}px`;
    bend(labelItems, cx - moveX, centerY - moveY - caption, 1.85 * radius, strength);
    const focus = Math.min(1, progress / 0.22);
    sky.style.setProperty("--focus", focus);
    text.focus = focus * reading;
    projectCopy(cx, centerY, radius, moveX, moveY, progress, stacked);
    bend(actionItems, cx - moveX, centerY - moveY - gap, 1.72 * radius, strength);
    // Keep the glow subdued until it has passed the links above Bonus.
    text.pinned = arrival > 0 ? 1 - smoothstep(0.5, 0.84, arrival) : 1 - smoothstep(0, radius, cy);
    const reach = pageReach * radius;
    bend(pageItems, cx, centerY, reach, strength, scroll - 20);
    projectPreview(cx, centerY, radius);
    bendRules(cx, centerY, reach, scroll);
  }

  function render() {
    if (document.hidden) return;
    if (!draw) {
      if (!viewer.open) return;
      // Without WebGL, animate the still from the same position as the disc.
      const art = bonusArt.getBoundingClientRect();
      const t = zoom();
      const x = mix(art.left + art.width / 2, innerWidth / 2, t);
      const y = mix(art.top + art.height / 2, innerHeight / 2, t);
      const width = mix(Math.min(art.width, art.height * 1.6), Math.min(innerWidth * 1.8, innerHeight * 1.6), t);
      viewer.style.setProperty("--still", `${width}px`);
      viewer.style.setProperty("--position", `translate(${x}px, ${y}px) translate(-50%, -50%)`);
      return;
    }
    if (!geometry) resize();
    if (scrollChanged) positionLens();
    const { cx, cy, radius, dx, dy, arrival } = projection;
    const { ratioX, ratioY, radius: skyRadius } = geometry;
    const degrees = mix(discTilt, bonusTilt, arrival);
    const inclination = mix(degrees, tilt.valueAsNumber, zoom());
    draw(cx * ratioX, cy * ratioY, radius * ratioY, inclination, seconds,
      dx / skyRadius, -dy / skyRadius, text, radius / skyRadius);
    if (!canvas.classList.contains("ready")) canvas.classList.add("ready");
  }

  function tick(now) {
    if (!draw && !direction) return;
    frame = requestAnimationFrame(tick);
    const elapsed = now - previous;
    // The text moves through the ray field even after the lens is pinned.
    if (elapsed < (scrollChanged || direction ? framePeriod / 2 : framePeriod) - 1) return;
    seconds += Math.min(elapsed, 100) / 1000;
    previous = now;
    if (direction) advanceView(Math.min(elapsed, 100));
    if (quality === 1) {
      slowFrames = elapsed > framePeriod * 1.45 ? slowFrames + 1 : Math.max(0, slowFrames - 1);
      if (slowFrames >= 8) {
        quality = 0.7;
        geometry = null;
      }
    }
    render();
  }

  function update() {
    cancelAnimationFrame(frame);
    scrollChanged = true;
    if (document.hidden) return;
    render();
    if (reduced.matches || (!draw && !direction)) return;
    previous = performance.now();
    frame = requestAnimationFrame(tick);
  }

  function initialize() {
    draw = createBlackHole(canvas, paragraphs.length);
    if (!draw) return;
    if (!wordmark.querySelector(".lensed")) prepareCopy();
    angle.hidden = false;
    geometry = null;
    update();
  }

  reduced.addEventListener("change", () => {
    if (viewer.open) viewer.close();
    geometry = null;
    update();
  });
  window.addEventListener("scroll", () => { scrollChanged = true; }, { passive: true });
  // Below the sky's minimum height a viewport resize need not resize the sky.
  window.addEventListener("resize", () => {
    geometry = null;
    scrollChanged = true;
    if (viewer.open && (!draw || reduced.matches)) render();
  });
  if (!still.complete) {
    window.addEventListener("load", () => {
      if (draw && geometry && tracking() && !previewBox) {
        measurePreview();
        scrollChanged = true;
      }
    }, { once: true });
  }
  document.addEventListener("visibilitychange", update);
  const observer = new ResizeObserver(() => {
    // Fitting translated sections can resize the body we are observing.
    // Leave layout changes to the next frame, outside the observer callback.
    geometry = null;
    requestAnimationFrame(() => {
      if (!geometry) render();
    });
  });
  observer.observe(sky);
  observer.observe(document.body);

  // A transparent modal takes care of keyboard focus and makes the page
  // inert. Keep the live canvas in place, with one clock for camera and UI.
  function advanceView(elapsed) {
    view = Math.max(0, Math.min(1, view + direction * elapsed / (direction > 0 ? 860 : 700)));
    document.body.style.setProperty("--leave", smoothstep(0, 0.7, view));
    viewer.style.setProperty("--enter", smoothstep(0.34, 1, view));
    scrollChanged = true;
    if (view === 0 && direction < 0) {
      direction = 0;
      viewer.close();
    } else if (view === 1) direction = 0;
  }

  // Unlike the visual bounds, layout offsets ignore the outgoing slide.
  function buttonCenter() {
    let y = expand.offsetHeight / 2;
    for (let node = expand; node; node = node.offsetParent) y += node.offsetTop;
    return y;
  }

  function closeView(event) {
    event.preventDefault();
    // Rotation can both reflow the page and clamp the previous scroll offset.
    const top = buttonCenter() - returnPosition * innerHeight;
    if (Math.abs(top - scrollY) > 1) window.scrollTo({ top, behavior: "instant" });
    if (view === 0) return viewer.close();
    direction = -1;
    update();
  }

  expand.hidden = false;
  expand.addEventListener("click", () => {
    returnPosition = (buttonCenter() - scrollY) / innerHeight;
    if (document.documentElement.clientWidth < innerWidth) {
      document.documentElement.style.scrollbarGutter = "stable";
    }
    if (tracking()) {
      direction = 1;
      advanceView(0);
    }
    viewer.showModal();
    update();
  });
  document.getElementById("close").addEventListener("click", closeView);
  viewer.addEventListener("cancel", closeView);
  viewer.addEventListener("close", () => {
    direction = view = 0;
    document.documentElement.style.removeProperty("scrollbar-gutter");
    document.body.style.removeProperty("--leave");
    viewer.style.removeProperty("--enter");
    expand.focus({ preventScroll: true });
    scrollChanged = true;
    render();
  });
  tilt.addEventListener("input", () => {
    viewer.querySelector("output").value = tilt.valueAsNumber.toFixed(1) + "°";
    if (reduced.matches) render();
  });
  canvas.addEventListener("webglcontextlost", event => {
    event.preventDefault();
    cancelAnimationFrame(frame);
    draw = null;
    angle.hidden = true;
    canvas.classList.remove("ready");
    stage.classList.remove("tracking");
    document.body.classList.remove("section-fit");
    resetContent();
    if (viewer.open) viewer.close();
  });
  // Bind the original strings before prepareCopy moves them. A change can
  // affect line breaks, the preview texture and the shared pin height even
  // when the body's total height stays the same.
  function remeasureCopy() {
    geometry = null;
    render();
  }
  setupLanguage(remeasureCopy);
  canvas.addEventListener("webglcontextrestored", initialize);
  initialize();
}

if (typeof exports !== "undefined") {
  exports.readingLimit = readingLimit;
  exports.readingPin = readingPin;
  exports.projectLens = projectLens;
  exports.lensMatrix = lensMatrix;
} else {
  startPage();
}
