// One message as text, rebuilt from rendered boundaries instead of from a raw
// string concatenation.
//
// Why this file exists
// --------------------
// A virtualised chat page renders nothing for a message that is off screen: the
// element is still in the DOM, but `innerText` comes back empty and only
// `textContent` survives. `textContent` has no notion of layout, so it glues
// neighbouring block elements together with no separator at all - a numbered
// list comes back as one enormous line. Measured on a real page, 70 items ended
// up inside a single 638-character line, which reads like a content shortfall
// when it is only a missing line break.
//
// So this helper reports a message as `{ text }` when the page can render it, and
// as `{ blocks }` when it cannot - an array of the lines the page's own
// boundaries still imply. The tracked relay joins those blocks with exactly one
// newline each (`Join-TrackingBlocks` in scripts/Relay-Tracked.psm1), so the
// joining policy is tested on the PowerShell side and this file answers one
// question only: where did the renderer put a line break?
//
// The rule, in one sentence: a block-level box or a <br> is a line boundary;
// ordinary whitespace in the source is not.
//
// Usage, inside an `observe.readExpression` (paste the definitions above the
// expression body; the expression itself is an expression, not a module):
//
//     return JSON.stringify({
//       turns: [...document.querySelectorAll(USER)].map(messageOf),
//       answers: [...document.querySelectorAll(ANSWER)].map(messageOf),
//       answerTurns: /* which user turn each answer belongs to */,
//     });
//
// Pre-formatted text keeps its own newlines: when the computed `white-space` is
// one of the `pre` family, a text node is split on its newlines verbatim instead
// of being collapsed, so nothing is invented and nothing is lost.

const BLOCK_DISPLAY = /^(block|flow-root|list-item|table|table-row|table-row-group|table-caption|flex|grid)$/;
const PRE_SPACE = /^(pre|pre-wrap|pre-line|break-spaces)$/;

function pageTextStyle(el, property) {
    try {
        const style = getComputedStyle(el);
        return style ? String(style[property] || '').toLowerCase() : '';
    } catch (e) {
        return '';
    }
}

// The lines of one element, taken from its own rendered boundaries.
function blocksOf(root) {
    const lines = [];
    let current = '';

    const flush = () => {
        const line = current.replace(/[ \t]+$/g, '').replace(/^[ \t]+/g, '');
        if (line !== '') { lines.push(line); }
        current = '';
    };

    const pushText = (raw, pre) => {
        if (!raw) { return; }
        if (pre) {
            // White-space is preserved by the renderer, so its newlines are real.
            raw.split(/\r\n|\r|\n/).forEach((part, index) => {
                if (index > 0) { flush(); }
                current += part;
            });
            return;
        }
        // Every other whitespace run collapses to a single space, which is what
        // the renderer does with it. It never becomes a line break.
        const collapsed = raw.replace(/\s+/g, ' ');
        if (collapsed !== '') { current += collapsed; }
    };

    const walk = node => {
        if (node.nodeType === 3) {
            pushText(node.nodeValue || '', PRE_SPACE.test(pageTextStyle(node.parentElement || node, 'whiteSpace')));
            return;
        }
        if (node.nodeType !== 1) { return; }
        const tag = String(node.tagName || '').toLowerCase();
        if (tag === 'script' || tag === 'style' || tag === 'noscript' || tag === 'template') { return; }
        const display = pageTextStyle(node, 'display');
        if (display === 'none') { return; }
        if (pageTextStyle(node, 'visibility') === 'hidden') { return; }
        if (tag === 'br') { flush(); return; }
        const isBlock = BLOCK_DISPLAY.test(display);
        if (isBlock) { flush(); }
        for (const child of node.childNodes) { walk(child); }
        if (isBlock) { flush(); }
    };

    walk(root);
    flush();
    return lines;
}

// What one turn or answer looks like in `observe.readExpression`.
function messageOf(el) {
    if (!el) { return { text: '' }; }
    let rendered = '';
    try { rendered = (el.innerText || '').trim(); } catch (e) { rendered = ''; }
    if (rendered !== '') { return { text: rendered }; }
    return { blocks: blocksOf(el) };
}

// ---------------------------------------------------------------- summary ----
//
// A summary card is not one run of text: it has headings, and it has lists whose
// numbers are part of what a reader sees. Both live in the markup and both are
// lost when the card is flattened to its innerText, so a card is reported as an
// ordered sequence of blocks instead:
//
//   { kind: 'text', heading: true, text: '...' }              a title or heading
//   { kind: 'list', ordered: true, start: 1, items: ['...'],
//     values: [null], numbered: false }                       a list and its own
//                                                             ordering semantics
//
// `ordered` comes from the element being an `<ol>`, `start` from its `start`
// attribute, `values` from each `<li value>`, and `numbered` says whether the
// item text already carries its own index, so a consumer must not add a second
// one. Nothing is guessed: an element that is neither `<ol>` nor `<ul>` is not a
// list, and a list with no ordering semantics is reported as unordered.

const HEADING_TAG = /^h[1-6]$/;
const OWN_INDEX = /^\s*\d+\s*[.)、．:：]\s*/;

function attributeOf(el, name) {
    try {
        return (el && typeof el.getAttribute === 'function') ? el.getAttribute(name) : null;
    } catch (e) {
        return null;
    }
}

function integerOrNull(value) {
    return (typeof value === 'string' && /^-?\d+$/.test(value)) ? parseInt(value, 10) : null;
}

function textOfNode(el) {
    const content = messageOf(el);
    if (content.text !== undefined && content.text !== '') { return content.text; }
    return (content.blocks || []).join('\n');
}

// One <ol>/<ul>, as a list block.
function listBlockOf(listEl) {
    const tag = String(listEl.tagName || '').toLowerCase();
    const items = [];
    const values = [];
    for (const child of listEl.children) {
        if (String(child.tagName || '').toLowerCase() !== 'li') { continue; }
        items.push(String(textOfNode(child) || '').trim());
        values.push(integerOrNull(attributeOf(child, 'value')));
    }
    const start = integerOrNull(attributeOf(listEl, 'start'));
    return {
        kind: 'list',
        ordered: (tag === 'ol'),
        start: start === null ? 1 : start,
        items: items,
        values: values,
        numbered: items.some(item => OWN_INDEX.test(item)),
    };
}

// A summary card's content, in reading order.
function summaryBlocksOf(root) {
    const blocks = [];
    const walk = el => {
        for (const child of el.children) {
            const tag = String(child.tagName || '').toLowerCase();
            if (tag === 'ol' || tag === 'ul') { blocks.push(listBlockOf(child)); continue; }
            // A wrapper that holds lists is a container, not a paragraph of its own.
            if (child.querySelector && child.querySelector('ol,ul')) { walk(child); continue; }
            const text = String(textOfNode(child) || '').trim();
            if (text !== '') { blocks.push({ kind: 'text', heading: HEADING_TAG.test(tag), text: text }); }
        }
    };
    walk(root);
    return blocks;
}

if (typeof module !== 'undefined' && module.exports) {
    module.exports = { blocksOf, messageOf, listBlockOf, summaryBlocksOf };
}
