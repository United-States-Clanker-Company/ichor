#if os(iOS)
import WebKit

/// A content controller owns this receiver. It never owns a page or reads a field's text.
@MainActor final class PageEdits: NSObject, WKScriptMessageHandler {
    private var frames = Set<String>()
    var dirty: Bool { !frames.isEmpty }
    func reset() { frames.removeAll() }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let id = body["id"] as? String, let dirty = body["dirty"] as? Bool else { return }
        if dirty { frames.insert(id) } else { frames.remove(id) }
    }
}

enum PageScript {
    @MainActor static let world = WKContentWorld.world(name: "Ichor")
    @MainActor static let tracker = WKUserScript(source: #"""
    (() => {
        const id = String(Math.random());
        const report = dirty => webkit.messageHandlers.edits.postMessage({ id, dirty });
        const edited = new Set();
        addEventListener('input', event => {
            if (!event.isTrusted) return;
            const element = event.composedPath()[0];
            if (element?.isContentEditable || element?.matches?.('input,textarea,select')) {
                if (!edited.size) report(true);
                edited.add(element.form || document);
            }
        }, true);
        const saved = event => queueMicrotask(() => {
            if (!event.defaultPrevented && edited.delete(event.target) && !edited.size) report(false);
        });
        addEventListener('submit', saved, true);
        addEventListener('reset', saved, true);
        addEventListener('pagehide', () => { if (edited.size) report(false); });
        addEventListener('pageshow', () => { if (edited.size) report(true); });
    })();
    """#, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)

    // Serialize a bounded view of the live DOM. No cloning or attaching nodes (which can
    // trigger resource requests), scripts, form values or editable text. Bloodletter owns
    // article extraction, picture references, inline structure and document construction.
    static let capture = #"""
    if (!document.body || !['text/html', 'application/xhtml+xml', 'text/plain'].includes(document.contentType)) return null;
    const limit = 4 * 1024 * 1024;
    const skip = new Set(['script','style','noscript','template','link','meta','input','button','textarea',
                          'select','option','datalist','iframe','canvas','object','embed','audio','video','svg']);
    const empty = new Set(['br','hr','img','wbr','source','area','col','base','track']);
    const html = [];
    let size = 0, nodes = 0;
    function append(s) {
        if ((size += s.length) > limit) throw new RangeError();
        html.push(s);
    }
    function escape(s) {
        if (s.length > limit - size) throw new RangeError();
        return s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');
    }
    function attribute(key, value) {
        if (value && value.length <= 4096) append(' ' + key + '="' + escape(value) + '"');
    }
    let sensitive = !!document.querySelector('input[type=password i],[autocomplete*="cc-" i],[autocomplete*="one-time-code" i]');
    function write(node, depth) {
        if (++nodes > 65536 || depth > 125) throw new RangeError();
        if (node.nodeType === 3) { append(escape(node.data)); return; }
        if (node.nodeType !== 1) return;
        const tag = node.localName;
        if (tag === 'input' && (node.type === 'password' || /cc-|one-time-code/i.test(node.autocomplete))) sensitive = true;
        if (!/^[a-z][a-z0-9-]*$/.test(tag) || skip.has(tag) || node.hidden || node.isContentEditable ||
            node.getAttribute('aria-hidden') === 'true' || node.getAttribute('role') === 'textbox') return;
        const style = getComputedStyle(node);
        if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') return;
        append('<' + tag);
        for (const key of ['dir', 'lang', 'class', 'role', 'colspan', 'rowspan', 'start']) attribute(key, node.getAttribute(key));
        if (tag === 'a') attribute('href', node.href);
        if (tag === 'img') {
            attribute('src', node.currentSrc || node.src);
            attribute('width', String(node.naturalWidth || node.width));
            attribute('height', String(node.naturalHeight || node.height));
            attribute('alt', node.alt);
        }
        append('>');
        if (empty.has(tag)) return;
        for (const child of (node.shadowRoot || node).childNodes) write(child, depth + 1);
        append('</' + tag + '>');
    }
    try {
        append('<html><head><title>' + escape(document.title.slice(0,1000)) + '</title>');
        for (const key of ['author','og:site_name']) {
            const meta = document.head?.querySelector('meta[name="' + key + '"],meta[property="' + key + '"]');
            if (meta?.content) {
                append('<meta name="' + key + '"');
                attribute('content', meta.content);
                append('>');
            }
        }
        append('</head>');
        write(document.body, 0);
        append('</html>');
        const result = html.join('');
        if (new TextEncoder().encode(result).length > limit) throw new RangeError();
        return { html: result, sensitive, address: document.URL };
    } catch (e) {
        if (e instanceof RangeError) return { tooLarge: true };
        throw e;
    }
    """#

    static let anchor = #"""
    for (let y = 50; y < innerHeight; y += 45) {
        const e = document.elementFromPoint(innerWidth / 2, y)?.closest('p,h1,h2,h3,li,blockquote,pre,td,figcaption');
        if (e && !e.isContentEditable && !e.querySelector('input,textarea,[contenteditable]')) {
            const text = e.innerText.trim().slice(0,160);
            if (text) return text;
        }
    }
    return '';
    """#

    static let endFind = #"""
    delete globalThis.ichorFind;
    CSS.highlights?.delete('ichor-find');
    CSS.highlights?.delete('ichor-current');
    """#

    // Search across inline tags, mapping normalized spaces back to UTF-16 DOM ranges.
    // A passage reveal does not alter a user's selection or in-progress find.
    static let search = #"""
    if (!document.body || !CSS.highlights || typeof Highlight === 'undefined' || document.contentType === 'application/pdf') return null;
    const limit = passage ? 1 : 5000;
    // Fold accents without truncating multi-letter decompositions (e.g.
    // Hangul). Only detached combining marks change UTF-16 offsets.
    const fold = (text, omitted) => text.replace(/[^\x00-\x7f]/gu, (c, i) => {
        const base = c.normalize('NFD').replace(/[\u0300-\u036f]/g, '');
        if (!base) { omitted?.push(i); return ''; }
        return base.length === c.length ? base : c;
    }).toLowerCase();
    const query = fold(words.replace(/\s+/gu, ' ').trim());
    if (!query) return { count: 0, current: 0 };
    const matches = [];
    let capped = false;
    function scan() {
        const search = new RegExp(query.replace(/[\\^$.*+?()[\]{}|]/g, '\\$&').replaceAll(' ', '\\s+'), 'g');
        const blocks = new Set(['p','li','h1','h2','h3','h4','h5','h6','td','th','blockquote','pre','figcaption','div','section','article','body']);
        const skip = 'script,style,noscript,textarea,select,template,button,[hidden],[aria-hidden=true],[role=textbox]';
        if (document.body.isContentEditable || document.body.matches(skip)) return;
        let block, line = '', runs = [], visited = 0, size = 0;
        function flush() {
            const omitted = [], text = fold(line, omitted);
            let run = 0, shift = 0;
            function offset(i) {
                while (shift < omitted.length && omitted[shift] <= i + shift) shift++;
                return i + shift;
            }
            for (let match; (match = search.exec(text));) {
                const start = offset(match.index), end = offset(match.index + match[0].length);
                while (run + 1 < runs.length && runs[run + 1].offset <= start) run++;
                const range = new Range();
                range.setStart(runs[run].node, start - runs[run].offset);
                while (run + 1 < runs.length && runs[run + 1].offset < end) run++;
                range.setEnd(runs[run].node, end - runs[run].offset);
                if (!range.getClientRects().length) continue;
                matches.push(range);
                if (matches.length === limit) { capped = !passage; return true; }
            }
            line = ''; runs = [];
            return false;
        }
        // A range cannot cross a tree boundary. Give each open shadow
        // root its own block, retaining visible slotted text in light DOM.
        function walk(root, parent, depth) {
            if (depth > 125) { capped = true; return false; }
            for (let n = root.firstChild; n; n = n.nextSibling) {
                if (++visited > 65536) { capped = true; return true; }
                if (n.nodeType === 1) {
                    if (n.isContentEditable || n.matches(skip)) continue;
                    const shadow = n.shadowRoot;
                    if (shadow) {
                        const style = getComputedStyle(n);
                        if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') continue;
                        if (walk(shadow, shadow, depth + 1)) return true;
                    }
                    if (walk(n, blocks.has(n.localName) ? n : parent, depth + 1)) return true;
                } else if (n.nodeType === 3) {
                    if ((size += n.length) > 4 * 1024 * 1024) { capped = true; return true; }
                    if (parent !== block) { if (flush()) return true; block = parent; }
                    if (n.previousSibling?.nodeName === 'BR') line += '\n';
                    runs.push({ node: n, offset: line.length });
                    line += n.data;
                }
            }
            return false;
        }
        walk(document.body, document.body, 0);
        if (matches.length < limit) flush();
    }
    const previous = globalThis.ichorFind;
    let current = 0;
    if (!passage && previous?.query === query && previous.matches.length &&
        previous.matches.every(r => r.startContainer.isConnected && !r.collapsed)) {
        matches.push(...previous.matches);
        current = (previous.current + step + matches.length) % matches.length;
        capped = previous.capped;
    } else {
        scan();
        if (step < 0 && matches.length) current = matches.length - 1;
    }
    if (!globalThis.ichorSheet) {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync('::highlight(ichor-find) { background-color: #ffdfa1; color: #151012 } ' +
                          '::highlight(ichor-current), ::highlight(ichor-passage) { background-color: #8c2335; color: white }');
        globalThis.ichorSheet = sheet;
    }
    for (const root of new Set(matches.map(range => range.startContainer.getRootNode()))) {
        if (!root.adoptedStyleSheets.includes(ichorSheet)) root.adoptedStyleSheets = [...root.adoptedStyleSheets, ichorSheet];
    }
    const range = matches[current];
    if (!passage) {
        globalThis.ichorFind = { query, matches, current, capped };
        CSS.highlights.set('ichor-find', new Highlight(...matches));
        CSS.highlights.set('ichor-current', Object.assign(new Highlight(...(range ? [range] : [])), { priority: 1 }));
    } else if (range && marked) {
        CSS.highlights.set('ichor-passage', Object.assign(new Highlight(range), { priority: 2 }));
        clearTimeout(globalThis.ichorFade);
        globalThis.ichorFade = setTimeout(() => CSS.highlights.delete('ichor-passage'), 4000);
    }
    if (range) {
        const rect = range.getBoundingClientRect();
        if (rect.top < 40 || rect.bottom > innerHeight - 70) {
            const target = range.startContainer.parentElement || range.startContainer.getRootNode().host;
            target?.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
            const top = range.getBoundingClientRect().top;
            if (top < 40 || top > innerHeight - 70) scrollBy({top: top - innerHeight / 3, behavior: 'instant'});
        }
    }
    return { count: matches.length, current: range ? current + 1 : 0, capped };
    """#
}
#endif
