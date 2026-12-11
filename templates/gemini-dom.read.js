// One page read for a Gemini-style web chat, expressed as the generic page model
// the tracked trial understands.
//
// This file is a single JavaScript *expression*. It is what a tracked
// destination points at with `observe.adapter: "gemini-dom"`, and the module
// passes its text to `orca eval --expression`. It returns a JSON string with
// `turns`, `answers`, `answerTurns`, `complete`, `streaming`, `send` and one
// extra `diagnostics` object that only the read-only preflight prints.
//
// Three rules this file keeps:
//
//   * It reads the rendered DOM only. It never touches a provider websocket, an
//     internal API, a cookie, a token or page storage, so there is nothing here
//     that can intercept a private protocol.
//   * Every selector is tiered: tier 1 is a semantic custom element or a
//     `data-test-id`, tier 2 is a bilingual aria label or a plain class, tier 3
//     is a structural last resort. The first tier that matches anything wins,
//     and any tier-2/3 win is reported as `degraded`, so a maintainer sees DOM
//     drift in the preflight output instead of in a silent behaviour change.
//   * A signal is reported only when the page can express it one way. The
//     reasoning container is excluded from the answer, and a visible error
//     surface is reported as a diagnostic string, never as a terminal quota
//     verdict: measured on a live page, wording-based quota matching fires with
//     no limit in force, and a false positive would close a live request.
//
// The line-boundary rule for a message the page has scrolled away from is the
// one `templates/page-text.js` documents (a block box or a `<br>` is a line;
// ordinary whitespace is not). The expression is self-contained, so the rule is
// repeated here in a trimmed form; `tests/gemini-dom.test.js` pins this copy
// against `templates/page-text.js` on the same stand-in DOM, so the two cannot
// drift apart unnoticed.

(() => {
    'use strict';

    // ------------------------------------------------------------- tiers ----
    const TIERS = {
        turns: [
            { id: 'gemini.user.query_element', tier: 1, css: 'user-query' },
            { id: 'gemini.user.query_text', tier: 2, css: '.query-text' }
        ],
        answers: [
            { id: 'gemini.turn.model_response', tier: 1, css: 'model-response' },
            { id: 'gemini.turn.response_container', tier: 2, css: '.response-container' }
        ],
        content: [
            { id: 'gemini.content.message_content', tier: 1, css: 'message-content' },
            { id: 'gemini.content.markdown', tier: 2, css: '.markdown' }
        ],
        reasoning: [
            { id: 'gemini.reasoning.model_thoughts', tier: 1, css: 'model-thoughts' },
            { id: 'gemini.reasoning.thoughts_class', tier: 2, css: '.thoughts' }
        ],
        actions: [
            { id: 'gemini.actions.message_actions', tier: 1, css: 'message-actions' },
            { id: 'gemini.actions.copy_button', tier: 2, css: 'copy-button' }
        ],
        stop: [
            { id: 'gemini.stop.aria_zh', tier: 1, css: 'button[aria-label="停止"]' },
            // Measured live: the localized control is exactly this, with no
            // data-testid at all.
            { id: 'gemini.stop.aria_zh_answer', tier: 1, css: 'button[aria-label="停止回答"]' },
            { id: 'gemini.stop.aria_en', tier: 1, css: 'button[aria-label="Stop"]' },
            { id: 'gemini.stop.aria_zh_any', tier: 2, css: 'button[aria-label*="停止"]' },
            { id: 'gemini.stop.class', tier: 2, css: 'button.stop-button' }
        ],
        send: [
            { id: 'gemini.send.test_id', tier: 1, css: 'button[data-test-id="send-button"]' },
            { id: 'gemini.send.aria_zh', tier: 2, css: 'button[aria-label="发送"]' },
            { id: 'gemini.send.aria_en', tier: 2, css: 'button[aria-label="Send"]' },
            { id: 'gemini.send.class', tier: 3, css: 'button.send-button' }
        ],
        editor: [
            { id: 'gemini.editor.ql_editor', tier: 1, css: 'rich-textarea .ql-editor[role="textbox"]' },
            { id: 'gemini.editor.prompt_input', tier: 1, css: '[data-test-id="prompt-input"][role="textbox"]' },
            { id: 'gemini.editor.aria_label', tier: 2, css: '[role="textbox"][aria-label*="Gemini"]' },
            { id: 'gemini.editor.contenteditable', tier: 3, css: 'rich-textarea [contenteditable="true"]' }
        ],
        errorSurface: [
            { id: 'gemini.error.snack_bar', tier: 1, css: 'mat-snack-bar-container' },
            { id: 'gemini.error.banner', tier: 2, css: '.error-banner' }
        ]
    };

    const hits = {};
    const degraded = [];

    const all = css => {
        try { return Array.from(document.querySelectorAll(css)); }
        catch (e) { return []; }
    };
    const within = (el, css) => {
        if (!el || typeof el.querySelectorAll !== 'function') { return []; }
        try { return Array.from(el.querySelectorAll(css)); }
        catch (e) { return []; }
    };
    const matches = (el, css) => {
        if (!el || typeof el.matches !== 'function') { return false; }
        try { return el.matches(css); }
        catch (e) { return false; }
    };

    // The first tier that matches anything wins. Nothing below tier 1 is allowed
    // to win silently.
    const pick = slot => {
        const entries = TIERS[slot] || [];
        for (const entry of entries) {
            const found = all(entry.css);
            if (found.length > 0) {
                hits[slot] = found.length;
                if (entry.tier > 1 && degraded.indexOf(entry.id) < 0) { degraded.push(entry.id); }
                return { entry: entry, elements: found };
            }
        }
        hits[slot] = 0;
        return { entry: null, elements: [] };
    };

    const isVisible = el => {
        try {
            if (!el || el.hidden === true) { return false; }
            const rects = (typeof el.getClientRects === 'function') ? el.getClientRects() : null;
            if (rects && rects.length === 0 && el.offsetParent === null) { return false; }
            return true;
        }
        catch (e) { return true; }
    };

    const textOf = el => {
        try { return String(el.innerText || '').trim(); }
        catch (e) { return ''; }
    };

    const inside = (el, containers) => containers.some(c => c === el || (c && typeof c.contains === 'function' && c.contains(el)));

    // ------------------------------------------------- line boundaries ------
    const BLOCK_DISPLAY = /^(block|flow-root|list-item|table|table-row|table-row-group|table-caption|flex|grid)$/;
    const PRE_SPACE = /^(pre|pre-wrap|pre-line|break-spaces)$/;

    const styleOf = (el, property) => {
        try {
            if (typeof getComputedStyle !== 'function') { return ''; }
            const style = getComputedStyle(el);
            return style ? String(style[property] || '').toLowerCase() : '';
        }
        catch (e) { return ''; }
    };

    const blocksOf = root => {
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
                raw.split(/\r\n|\r|\n/).forEach((part, index) => {
                    if (index > 0) { flush(); }
                    current += part;
                });
                return;
            }
            const collapsed = raw.replace(/\s+/g, ' ');
            if (collapsed !== '') { current += collapsed; }
        };
        const walk = node => {
            if (!node) { return; }
            if (node.nodeType === 3) {
                pushText(node.nodeValue || '', PRE_SPACE.test(styleOf(node.parentElement || node, 'whiteSpace')));
                return;
            }
            if (node.nodeType !== 1) { return; }
            const tag = String(node.tagName || '').toLowerCase();
            if (tag === 'script' || tag === 'style' || tag === 'noscript' || tag === 'template') { return; }
            const display = styleOf(node, 'display');
            if (display === 'none') { return; }
            if (styleOf(node, 'visibility') === 'hidden') { return; }
            if (tag === 'br') { flush(); return; }
            const isBlock = BLOCK_DISPLAY.test(display);
            if (isBlock) { flush(); }
            for (const child of node.childNodes || []) { walk(child); }
            if (isBlock) { flush(); }
        };
        walk(root);
        flush();
        return lines;
    };

    // What one turn or answer looks like in the page model: the text the page
    // rendered, or - when it renders nothing because the message is off screen -
    // the lines its own boundaries still imply.
    const messageOf = el => {
        if (!el) { return { text: '' }; }
        let rendered = '';
        try { rendered = String(el.innerText || '').trim(); }
        catch (e) { rendered = ''; }
        if (rendered !== '') { return { text: rendered }; }
        return { blocks: blocksOf(el) };
    };

    const pieceText = piece => {
        if (piece.text !== undefined && piece.text !== '') { return piece.text; }
        return (piece.blocks || []).join('\n');
    };

    // The final answer for one assistant turn, never the reasoning block beside
    // it: a reasoning container can reuse the very class the answer uses, so it
    // is subtracted by containment instead of by wording.
    // ------------------------------------------------------- lists ----------
    // A list marker is visible text, so an answer that contains a list is
    // reported as lines in which the marker is already written, and never as a
    // flattened paragraph with the numbers missing. What is reproduced is only a
    // numbering the page actually shows: a decimal or counter-driven ordered list
    // renders 1., 2., 3.; a lettered or roman one does not, and an unordered list
    // renders bullets that carry no text to copy, so neither is numbered. An item
    // that already begins with its own index is never given a second one.
    const OWN_INDEX = /^\s*\d+\s*[.)、．:：]\s*/;
    const DECIMAL_LIST_STYLE = /^(decimal|decimal-leading-zero)$/;

    const attrOf = (el, name) => {
        try { return (el && typeof el.getAttribute === 'function') ? el.getAttribute(name) : null; }
        catch (e) { return null; }
    };
    const intOf = value => {
        const parsed = parseInt(String(value === null || value === undefined ? '' : value), 10);
        return isNaN(parsed) ? null : parsed;
    };

    const numbersItsItems = listEl => {
        if (!/^ol$/i.test(String(listEl.tagName || ''))) { return false; }
        const style = styleOf(listEl, 'listStyleType');
        // `none` is not "no numbering": a live page numbered this list with a CSS
        // counter in `::before`, which is exactly a number on screen.
        if (style !== '' && style !== 'none' && !DECIMAL_LIST_STYLE.test(style)) { return false; }
        return true;
    };

    const listLinesOf = listEl => {
        const lines = [];
        const numbered = numbersItsItems(listEl);
        let counter = intOf(attrOf(listEl, 'start'));
        if (counter === null || counter < 0) { counter = 1; }
        let children = [];
        try { children = Array.from(listEl.children); }
        catch (e) { children = []; }
        for (const child of children) {
            if (!/^li$/i.test(String(child.tagName || ''))) { continue; }
            const explicit = intOf(attrOf(child, 'value'));
            if (explicit !== null && explicit > 0) { counter = explicit; }
            const parts = pieceText(messageOf(child)).split('\n').map(line => line.trim()).filter(line => line !== '');
            if (parts.length === 0) { counter++; continue; }
            const carriesItsOwn = OWN_INDEX.test(parts[0]);
            if (numbered && !carriesItsOwn) { lines.push(counter + '. ' + parts[0]); }
            else { lines.push(parts[0]); }
            for (const extra of parts.slice(1)) { lines.push(extra); }
            counter++;
        }
        return lines;
    };

    const answerBlocksOf = root => {
        const lines = [];
        const walk = el => {
            let children = [];
            try { children = Array.from(el.children); }
            catch (e) { children = []; }
            for (const child of children) {
                const tag = String(child.tagName || '').toLowerCase();
                if (tag === 'script' || tag === 'style' || tag === 'noscript' || tag === 'template') { continue; }
                if (tag === 'ol' || tag === 'ul') {
                    for (const line of listLinesOf(child)) { lines.push(line); }
                    continue;
                }
                if (within(child, 'ol, ul').length > 0) { walk(child); continue; }
                for (const line of pieceText(messageOf(child)).split('\n')) {
                    if (line.trim() !== '') { lines.push(line.trim()); }
                }
            }
        };
        walk(root);
        return lines;
    };

    const contentFor = turnEl => {
        const reasoning = [];
        for (const entry of TIERS.reasoning) { reasoning.push(...within(turnEl, entry.css)); }
        for (const entry of TIERS.content) {
            const found = within(turnEl, entry.css).filter(node => !inside(node, reasoning));
            if (found.length > 0) { return { nodes: found, reasoning: reasoning }; }
        }
        return { nodes: [], reasoning: reasoning };
    };

    const answerOf = turnEl => {
        const content = contentFor(turnEl);
        const nodes = content.nodes;
        if (nodes.length === 0) {
            // A turn that shows a reasoning block but no separable answer is
            // reported as an answer we could not read, never as the reasoning.
            if (content.reasoning.length > 0) { return { text: '' }; }
            return messageOf(turnEl);
        }
        // A list is not decoration: its markers are part of what a reader sees,
        // and flattening the answer to text drops them. Measured live, this page
        // renders an ordered list with `list-style-type: none` whose numbering
        // comes from a CSS counter in `::before`, so the numbers exist on screen
        // even though no list marker text can be read anywhere.
        if (nodes.some(node => within(node, 'ol, ul').length > 0) || nodes.some(node => /^(ol|ul)$/i.test(String(node.tagName || '')))) {
            return { blocks: answerBlocksOf(nodes[0]) };
        }
        if (nodes.length === 1) { return messageOf(nodes[0]); }
        return { text: nodes.map(node => pieceText(messageOf(node))).filter(text => text !== '').join('\n\n') };
    };

    const turnOf = turnEl => {
        const queryText = within(turnEl, '.query-text');
        return messageOf(queryText.length > 0 ? queryText[queryText.length - 1] : turnEl);
    };

    // ------------------------------------------------------------ model -----
    const turnSlot = pick('turns');
    const answerSlot = pick('answers');

    const turns = [];
    const answers = [];
    const answerTurns = [];
    let paired = 0;

    const descriptors = [];
    if (turnSlot.entry) { descriptors.push({ kind: 'turn', css: turnSlot.entry.css }); }
    if (answerSlot.entry) { descriptors.push({ kind: 'answer', css: answerSlot.entry.css }); }
    if (descriptors.length > 0) {
        // A selector list comes back in document order, which is the only way to
        // say which user turn an assistant bubble belongs to without guessing.
        const nodes = all(descriptors.map(descriptor => descriptor.css).join(', '));
        let currentTurn = -1;
        for (const node of nodes) {
            const turnDescriptor = descriptors.find(descriptor => descriptor.kind === 'turn' && matches(node, descriptor.css));
            if (turnDescriptor) {
                turns.push(turnOf(node));
                currentTurn = turns.length - 1;
                continue;
            }
            const answerDescriptor = descriptors.find(descriptor => descriptor.kind === 'answer' && matches(node, descriptor.css));
            if (answerDescriptor) {
                answers.push(answerOf(node));
                answerTurns.push(currentTurn);
                if (currentTurn >= 0) { paired++; }
            }
        }
    }
    if (answers.length === 0 && answerSlot.elements.length > 0) {
        // The combined read produced nothing (a page that cannot answer
        // `matches`), so the answers are reported without turn identity rather
        // than with a guessed one.
        for (const node of answerSlot.elements) { answers.push(answerOf(node)); }
    }

    // ------------------------------------------- generation and completion --
    // A localized build labels its stop control in its own words: a live page
    // showed an enabled, displayed button reading 停止回答 with no usable
    // aria-label, so a selector-only stop slot reported none and the page looked
    // idle while it was still answering. A stop control is therefore whatever
    // visible, enabled button-ish element carries a stop word, in either
    // language, or matches one of the tier selectors.
    const STOP_WORDS = /停止|停止回答|停止生成|中止生成|取消生成|\bstop\b|\bstop\s+(?:answering|generating|responding)\b/i;
    const isEnabled = el => {
        try {
            if (!el) { return false; }
            if (el.disabled === true) { return false; }
            if (typeof el.getAttribute === 'function' && String(el.getAttribute('aria-disabled')) === 'true') { return false; }
            return true;
        }
        catch (e) { return true; }
    };
    const stopByText = () => {
        const found = [];
        let nodes = [];
        try { nodes = Array.from(document.querySelectorAll('button, [role="button"]')); }
        catch (e) { nodes = []; }
        for (const node of nodes) {
            if (!isVisible(node) || !isEnabled(node)) { continue; }
            const label = String((typeof node.getAttribute === 'function' ? node.getAttribute('aria-label') : '') || '');
            const text = textOf(node);
            const candidate = label !== '' ? label : text;
            // A whole answer is not a stop control: only a short label counts.
            if (candidate === '' || candidate.length > 60) { continue; }
            if (!STOP_WORDS.test(candidate)) { continue; }
            found.push(node);
        }
        return found;
    };

    const stop = pick('stop');
    const actions = pick('actions');
    const textStops = stopByText();
    const stopElements = new Set();
    for (const element of stop.elements) { if (isVisible(element) && isEnabled(element)) { stopElements.add(element); } }
    for (const element of textStops) { stopElements.add(element); }
    const generating = stopElements.size > 0;
    hits.stop = stopElements.size;

    const lastAnswerEl = answerSlot.elements.length > 0 ? answerSlot.elements[answerSlot.elements.length - 1] : null;
    const lastHasActions = (actions.entry && lastAnswerEl)
        ? (within(lastAnswerEl, actions.entry.css).length > 0)
        : false;

    // A finished answer in an older turn says nothing about the turn now being
    // answered: a live read reported one completed old answer with its action bar
    // while the newest question had none, and a completion claimed from it would
    // have been a claim about the wrong turn. So when the pairing is known and the
    // newest user turn has no answer of its own, no completion is claimed at all.
    let pendingTurn = null;
    if (turns.length > 0) {
        if (answers.length === 0) {
            pendingTurn = true;
        }
        else if (answerTurns.length === answers.length) {
            const paired = answerTurns.filter(turn => typeof turn === 'number' && turn >= 0);
            const newestAnswered = paired.length > 0 ? Math.max(...paired) : -1;
            pendingTurn = newestAnswered < turns.length - 1;
        }
    }

    let complete = null;
    if (generating) {
        complete = false;
    }
    else if (pendingTurn === true) {
        // No claim either way: the current turn has produced nothing yet, and an
        // older answer's action bar is not evidence about it.
        complete = null;
    }
    else if (actions.entry) {
        complete = lastHasActions;
    }

    // ------------------------------------------------------------- send -----
    // Structural facts only, and never a terminal verdict: a disabled send
    // control under text, or a visible error surface, is reported so the
    // operator can see it. Neither is classified as quota, because the measured
    // page fires a wording match with no limit in force, and `send_rejected` is
    // terminal: a false positive would close a live request that never failed.
    const send = pick('send');
    const editor = pick('editor');
    const errorSurface = pick('errorSurface');
    const editorEl = editor.elements.length > 0 ? editor.elements[0] : null;
    let composerText = '';
    if (editorEl) {
        composerText = String(editorEl.value !== undefined && editorEl.value !== null ? editorEl.value : (editorEl.innerText || ''));
    }
    const sendButton = send.elements.length > 0 ? send.elements[0] : null;
    const sendDisabled = !!sendButton && (
        sendButton.disabled === true ||
        String(sendButton.getAttribute ? sendButton.getAttribute('aria-disabled') : '') === 'true' ||
        (sendButton.classList && typeof sendButton.classList.contains === 'function' && sendButton.classList.contains('disabled'))
    );

    let hint = '';
    if (composerText.trim() !== '' && sendDisabled) {
        hint = 'send_control_disabled_with_text_in_the_composer';
    }
    else if (errorSurface.elements.length > 0) {
        hint = 'an_error_surface_is_visible_on_the_page';
    }

    return JSON.stringify({
        turns: turns,
        answers: answers,
        answerTurns: answerTurns,
        complete: complete,
        streaming: generating,
        pendingTurn: pendingTurn,
        send: { status: 'ok', detail: hint },
        diagnostics: {
            slots: hits,
            degraded: degraded,
            turns: turns.length,
            answers: answers.length,
            paired: paired,
            lastAnswerHasActions: !!lastHasActions,
            stopControls: stopElements.size,
            stopByText: textStops.length,
            pendingTurn: pendingTurn
        }
    });
})()
