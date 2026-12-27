import WebKit

/// Ichor's only code inside a page. It runs in an isolated world, so pages can neither call it nor see its variables.
enum PageScript {
    @MainActor static let world = WKContentWorld.world(name: "Ichor")
    @MainActor static let userScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)

    static let source = #"""
(() => {
  if (globalThis.ichor) return;
  const main = window === window.top;
  const post = body => { try { webkit.messageHandlers.ichor.postMessage(body); } catch {} };

  // Unsaved text
  const touched = new Set();
  let reported = false;
  const field = e => e instanceof Element && (e.isContentEditable || e instanceof HTMLTextAreaElement || e instanceof HTMLSelectElement ||
    e instanceof HTMLInputElement && !['button', 'submit', 'reset', 'image', 'hidden', 'search'].includes(e.type));
  const changed = e => {
    if (!e.isConnected) return false;
    if (e instanceof HTMLSelectElement) return true;
    if (e instanceof HTMLInputElement && ['checkbox', 'radio'].includes(e.type)) return e.checked !== e.defaultChecked;
    if ('defaultValue' in e) return e.value !== e.defaultValue && e.value !== '';
    return e.textContent.trim() !== '';
  };
  const dirty = () => [...touched].some(changed);
  const report = () => { const now = dirty(); if (now !== reported) { reported = now; post({ dirty: now }); } };
  addEventListener('input', event => {
    const target = event.composedPath()[0];
    if (event.isTrusted && field(target)) {
      touched.add(target.isContentEditable ? target.closest('[contenteditable]') ?? target : target);
      report();
    }
  }, true);
  addEventListener('submit', event => queueMicrotask(() => { if (!event.defaultPrevented) { touched.clear(); report(); } }), true);

  // Place in the page, reported once scrolling stops
  let resting;
  if (main) addEventListener('scroll', () => { clearTimeout(resting); resting = setTimeout(() => post({ place: position() }), 400); }, { passive: true, capture: true });

  // Text search
  const hiddenTags = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'TEXTAREA', 'SELECT', 'OPTION', 'TITLE', 'HEAD']);
  const fold = c => {
    const lower = c.toLowerCase();
    if (lower.length !== 1) return c;
    return lower.charCodeAt(0) < 128 ? lower : lower.normalize('NFD')[0].toLowerCase();
  };
  const foldAll = text => [...text.replace(/\s+/gu, ' ')].flatMap(c => c.split('')).map(fold).join('');
  function* segments(root) {
    const inline = new Map();
    const isInline = e => {
      if (!inline.has(e)) inline.set(e, /^(inline|contents|ruby)/.test(getComputedStyle(e).display) && e.tagName !== 'BR');
      return inline.get(e);
    };
    let text = [], nodes = [], offsets = [], space = true;
    const flush = () => {
      const result = text.length ? { text: text.join(''), nodes, offsets } : null;
      text = []; nodes = []; offsets = []; space = true;
      return result;
    };
    const stack = [{ node: root, block: false }];
    while (stack.length) {
      const { node, block } = stack.pop();
      if (block) { const s = flush(); if (s) yield s; if (!node) continue; }
      if (node.nodeType === 3) {
        const data = node.data;
        for (let i = 0; i < data.length; i++) {
          const blank = /\s/u.test(data[i]);
          if (blank && space) continue;
          space = blank;
          text.push(blank ? ' ' : fold(data[i])); nodes.push(node); offsets.push(i);
        }
        continue;
      }
      if (node.nodeType !== 1 && node.nodeType !== 11) continue;
      if (node.nodeType === 1 && hiddenTags.has(node.tagName)) continue;
      const boundary = node.nodeType === 1 && !isInline(node);
      if (boundary) { const s = flush(); if (s) yield s; stack.push({ node: null, block: true }); }
      const children = (node.shadowRoot ?? node).childNodes;
      for (let i = children.length - 1; i >= 0; i--) stack.push({ node: children[i], block: false });
    }
    const s = flush();
    if (s) yield s;
  }
  const limit = 5000;
  const search = (query, most = limit) => {
    const wanted = foldAll(query), found = [];
    if (!wanted.trim() || !document.body) return found;
    for (const { text, nodes, offsets } of segments(document.body)) {
      for (let at = text.indexOf(wanted); at >= 0; at = text.indexOf(wanted, at + wanted.length)) {
        const last = at + wanted.length - 1;
        const range = new Range();
        range.setStart(nodes[at], offsets[at]);
        range.setEnd(nodes[last], offsets[last] + 1);
        if (!range.getClientRects().length) continue;
        found.push(range);
        if (found.length >= most) return found;
      }
    }
    return found;
  };
  let sheet;
  const paint = (name, ranges) => {
    if (!sheet) {
      sheet = new CSSStyleSheet();
      sheet.replaceSync(`::highlight(ichor-find){background-color:#ffd9a0;color:#111}
        ::highlight(ichor-current){background-color:#ff354c;color:#fff}::highlight(ichor-passage){background-color:#ffc9cf;color:#111}`);
    }
    if (!document.adoptedStyleSheets.includes(sheet)) document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
    if (ranges.length) CSS.highlights.set(name, Object.assign(new Highlight(...ranges.slice(0, limit)), { priority: name === 'ichor-find' ? 0 : 1 }));
    else CSS.highlights.delete(name);
  };
  const show = range => {
    const seen = () => { const r = range.getBoundingClientRect(); return r.top >= 60 && r.bottom <= innerHeight - 30 && r.left >= 0 && r.right <= innerWidth; };
    if (seen()) return;
    const parent = range.startContainer.parentElement;
    parent.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
    if (!seen()) scrollBy({ top: range.getBoundingClientRect().top - innerHeight / 3, behavior: 'instant' });
  };
  let matches = [], current = -1, words = '';
  const find = (query, step) => {
    if (typeof Highlight === 'undefined') return null;
    if (query !== words || matches.some(r => !r.startContainer.isConnected || r.collapsed)) {
      const before = matches[current];
      const top = before && before.startContainer.isConnected ? before.getBoundingClientRect().top : 0;
      words = query;
      matches = search(query);
      current = matches.findIndex(r => r.getBoundingClientRect().top >= top - 1);
      if (current < 0 && matches.length) current = 0;
      if (step < 0 && matches.length) current = (current - 1 + matches.length) % matches.length;
    } else if (matches.length) {
      current = (current + step + matches.length) % matches.length;
    }
    paint('ichor-find', matches);
    paint('ichor-current', current >= 0 ? [matches[current]] : []);
    if (current >= 0) show(matches[current]);
    return { count: matches.length, current: current + 1, capped: matches.length >= limit };
  };
  const endFind = () => {
    if (typeof Highlight === 'undefined') return;
    if (matches[current]?.startContainer.isConnected) {
      getSelection().removeAllRanges();
      getSelection().addRange(matches[current]);
    }
    matches = []; current = -1; words = '';
    paint('ichor-find', []); paint('ichor-current', []);
  };

  // Reading position and passages
  const blocks = 'p,li,pre,h1,h2,h3,h4,h5,h6,blockquote,td,dd,dt,figcaption';
  const position = () => {
    const page = document.scrollingElement;
    if (!page) return { fraction: 0, anchor: '' };
    const room = page.scrollHeight - innerHeight;
    let anchor = '';
    for (let y = 70; y < innerHeight && !anchor; y += 45) {
      for (const x of [innerWidth / 2, innerWidth / 3]) {
        const text = document.elementFromPoint(x, y)?.closest(blocks)?.textContent.replace(/\s+/gu, ' ').trim();
        if (text) { anchor = text.slice(0, 160); break; }
      }
    }
    return { fraction: room > 0 ? Math.min(1, Math.max(0, page.scrollTop / room)) : 0, anchor };
  };
  let fade;
  const reveal = (text, mark) => {
    const clean = text.replace(/\s+/gu, ' ').trim();
    for (const size of [clean.length, 120, 60, 30]) {
      if (size > clean.length || !clean) continue;
      const [range] = search(clean.slice(0, size), 1);
      if (!range) continue;
      show(range);
      if (mark && typeof Highlight !== 'undefined') {
        paint('ichor-passage', [range]);
        clearTimeout(fade);
        fade = setTimeout(() => paint('ichor-passage', []), 4000);
      }
      return true;
    }
    return false;
  };

  // Document capture. Form values and editable text are never read.
  const skipped = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'LINK', 'META', 'NAV', 'FOOTER', 'BUTTON', 'INPUT', 'SELECT', 'TEXTAREA',
    'DIALOG', 'OPTION', 'DATALIST', 'PROGRESS', 'METER', 'MAP']);
  const media = { VIDEO: 'video', AUDIO: 'audio', IFRAME: 'embedded page', FRAME: 'embedded page', CANVAS: 'canvas', OBJECT: 'embedded page', EMBED: 'embedded page', MATH: 'formula' };
  const junk = /(^|[\s_-])(share|sharing|social|related|recommend\w*|promo\w*|advert\w*|ads?|sponsor\w*|newsletter|subscribe|cookie\w*|breadcrumbs?|skip-link|sr-only|visually-hidden|mw-editsection|noprint)([\s_-]|$)/i;
  const marks = { B: 'strong', STRONG: 'strong', I: 'em', EM: 'em', CITE: 'em', VAR: 'em', DFN: 'em', CODE: 'code', KBD: 'code', SAMP: 'code', TT: 'code',
    SUB: 'sub', SUP: 'sup', MARK: 'mark', S: 'strike', DEL: 'strike', STRIKE: 'strike' };
  const size = e => e.textContent.replace(/\s+/gu, ' ').trim().length;
  const sensitive = () => [...document.querySelectorAll('input')].some(i => (i.type === 'password' || /^cc-|one-time-code/.test(i.autocomplete)) && i.getClientRects().length > 0);
  const capture = () => {
    const styles = new Map(), omitted = new Map(), pictures = [];
    // Two short strings each. Holding live style objects cost several megabytes a page.
    const style = e => {
      if (!styles.has(e)) { const { display, visibility } = getComputedStyle(e); styles.set(e, { display, visibility }); }
      return styles.get(e);
    };
    const omit = kind => omitted.set(kind, (omitted.get(kind) ?? 0) + 1);
    const gone = e => {
      if (skipped.has(e.tagName) || e.hidden || e.getAttribute('aria-hidden') === 'true' && !e.querySelector('img')) return true;
      const s = style(e);
      if (s.display === 'none' || s.visibility === 'hidden') return true;
      if (e.isContentEditable) { omit('editable text'); return true; }
      const name = `${e.id} ${typeof e.className === 'string' ? e.className : ''}`;
      return junk.test(name) && size(e) < 600 && !['BODY', 'MAIN', 'ARTICLE'].includes(e.tagName);
    };
    const inlineBox = e => /^(inline|contents|ruby)/.test(style(e).display);

    // The smallest element that still holds most of the page's prose.
    const prose = new Map();
    let total = 0;
    for (const e of document.body.querySelectorAll('p,pre,blockquote,li,td,dd,h1,h2,h3')) {
      if (e.closest('nav,footer,[role=navigation],[role=contentinfo],[role=dialog],[contenteditable]') || e.querySelector('p,pre,li,td') || !e.getClientRects().length) continue;
      const links = [...e.querySelectorAll('a')].reduce((n, a) => n + size(a), 0), length = size(e) - links;
      if (length < 25) continue;
      total += length;
      for (let up = e.parentElement; up; up = up.parentElement) prose.set(up, (prose.get(up) ?? 0) + length);
    }
    let root = document.body;
    if (total >= 200) {
      for (let next = root; next;) {
        root = next;
        next = [...root.children].find(c => (prose.get(c) ?? 0) >= total * 0.8);
      }
    }
    const readable = total >= 700;

    const absolute = href => { try { const url = new URL(href, document.baseURI); return ['http:', 'https:', 'mailto:'].includes(url.protocol) ? url.href : null; } catch { return null; } };
    const picture = e => {
      const box = e.getBoundingClientRect();
      const width = Math.round(e.naturalWidth || box.width), height = Math.round(e.naturalHeight || box.height);
      if (width < 48 || height < 48 || box.width && box.width < 48) return null;
      const src = absolute(e.currentSrc || e.src);
      const id = src && /^https?:/.test(src) ? pictures.push({ src, width, height }) - 1 : undefined;
      return { id, width, height, alt: (e.alt || '').trim() };
    };
    const push = (spans, t, m, h) => {
      if (!t) return;
      const last = spans.at(-1);
      if (/^ /.test(t) && (!last || /[ \n]$/.test(last.t))) t = t.slice(1);
      if (!t) return;
      if (last && last.h === h && String(last.m ?? '') === String(m)) last.t += t;
      else spans.push({ t, ...(m.length ? { m: [...m] } : {}), ...(h ? { h } : {}) });
    };
    const flow = parent => {
      const out = [];
      let spans = [];
      const end = () => {
        const last = spans.at(-1);
        if (last) { last.t = last.t.trimEnd(); if (!last.t) spans.pop(); }
        if (spans.some(s => s.t.trim())) out.push({ id: '', kind: 'paragraph', spans });
        spans = [];
      };
      const walk = (node, m, h) => {
        if (node.nodeType === 3) { push(spans, node.data.replace(/\s+/gu, ' '), m, h); return; }
        if (node.nodeType !== 1 || gone(node)) return;
        const tag = node.tagName.toUpperCase();
        if (tag === 'BR') { if (spans.length) { spans.at(-1).t = spans.at(-1).t.trimEnd() + '\n'; } return; }
        if (tag === 'IMG') { const image = picture(node); if (image) { end(); out.push({ id: '', kind: 'figure', image }); } return; }
        if (media[tag]) { if (node.getClientRects().length) omit(media[tag]); return; }
        if (tag === 'SVG') { const r = node.getBoundingClientRect(); if (r.width > 80 && r.height > 80) omit('drawing'); return; }
        const block = special(tag, node);
        if (block) { end(); out.push(...block); return; }
        const inline = inlineBox(node), nextMarks = marks[tag] && !m.includes(marks[tag]) ? [...m, marks[tag]] : m;
        const nextLink = tag === 'A' && node.hasAttribute('href') ? absolute(node.getAttribute('href')) ?? undefined : h;
        if (!inline) end();
        if (tag === 'Q') push(spans, '“', m, h);
        for (const child of (node.shadowRoot ?? node).childNodes) walk(child, inline ? nextMarks : m, nextLink);
        if (tag === 'Q') push(spans, '”', m, h);
        if (!inline) end();
      };
      for (const child of (parent.shadowRoot ?? parent).childNodes) walk(child, [], undefined);
      end();
      return out;
    };
    const textOf = e => { const parts = flow(e); return parts.flatMap((b, i) => [...(i && b.spans ? [{ t: ' ' }] : []), ...(b.spans ?? [])]); };
    const special = (tag, e) => {
      if (/^H[1-6]$/.test(tag)) { const spans = textOf(e); return spans.length ? [{ id: '', kind: 'heading', level: +tag[1], spans }] : []; }
      if (tag === 'PRE') return [{ id: '', kind: 'code', text: e.innerText.replace(/\n$/, ''), language: (e.className + ' ' + (e.querySelector('code')?.className ?? '')).match(/(?:language|lang|highlight-source)-([\w+#-]+)/)?.[1] }];
      if (tag === 'HR') return [{ id: '', kind: 'rule' }];
      if (tag === 'BLOCKQUOTE') { const inner = flow(e); return inner.length ? [{ id: '', kind: 'quote', blocks: inner }] : []; }
      if (tag === 'UL' || tag === 'OL') {
        const items = [...e.children].filter(c => c.tagName === 'LI' && !gone(c)).map(li => {
          const inner = flow(li), lead = inner[0]?.kind === 'paragraph' ? inner.shift().spans : undefined;
          return { id: '', kind: 'item', ...(lead ? { spans: lead } : {}), ...(inner.length ? { blocks: inner } : {}) };
        }).filter(item => item.spans || item.blocks);
        return items.length ? [{ id: '', kind: 'list', ordered: tag === 'OL', ...(tag === 'OL' ? { start: e.start } : {}), blocks: items }] : [];
      }
      if (tag === 'FIGURE') {
        const caption = e.querySelector('figcaption'), images = [...e.querySelectorAll('img')].filter(i => !gone(i)).map(picture).filter(Boolean);
        if (!images.length) return null;
        const spans = caption ? textOf(caption) : [];
        return images.map((image, i) => ({ id: '', kind: 'figure', image, ...(i === images.length - 1 && spans.length ? { spans } : {}) }));
      }
      if (tag === 'TABLE') {
        const rows = [...e.rows].filter(r => !gone(r) && r.cells.length);
        const wide = Math.max(0, ...rows.map(r => r.cells.length));
        if (e.getAttribute('role') === 'presentation' || e.querySelector('table') || wide < 2 || wide > 64) return null;
        const caption = e.caption ? textOf(e.caption) : [];
        return [{ id: '', kind: 'table', ...(caption.length ? { spans: caption } : {}), rows: rows.map(r => [...r.cells].map(c => ({
          spans: textOf(c), ...(c.tagName === 'TH' ? { header: true } : {}), ...(c.colSpan > 1 ? { colspan: c.colSpan } : {}), ...(c.rowSpan > 1 ? { rowspan: c.rowSpan } : {}) }))) }];
      }
      return null;
    };

    const content = flow(root);
    const meta = name => document.querySelector(`meta[property="${name}"],meta[name="${name}"]`)?.content?.trim() || undefined;
    const heading = [...document.querySelectorAll('h1')].find(h => h.getClientRects().length && size(h) > 2);
    const plain = heading?.textContent.replace(/\s+/gu, ' ').trim();
    const title = (readable && plain && document.title.includes(plain.slice(0, 30)) ? plain : meta('og:title') || document.title || plain || location.hostname).trim();
    const first = content.findIndex(b => b.kind === 'heading');
    if (first >= 0 && first < 3 && content[first].spans.map(s => s.t).join('').trim() === title) content.splice(first, 1);
    return JSON.stringify({ readable, sensitive: sensitive(), pictures, document: {
      ichor_document: 1, title, byline: meta('author') || meta('article:author')?.replace(/^https?:.*/, '') || document.querySelector('[rel=author]')?.textContent.trim() || undefined,
      site: meta('og:site_name') || location.hostname || undefined, language: document.documentElement.lang || undefined, direction: getComputedStyle(root).direction,
      source: location.href, captured: Date.now() / 1000, omitted: [...omitted].map(([kind, count]) => ({ kind, count })), blocks: content } });
  };

  Object.defineProperty(globalThis, 'ichor', { value: Object.freeze({ dirty, find, endFind, position, reveal, sensitive, capture: main ? capture : undefined }) });
})();
"""#
}
