// Behaviour test for templates/gemini-dom.read.js: the Gemini-shaped page read
// the tracked trial uses when a destination opts in with
// `observe.adapter: "gemini-dom"`.
//
// Run: node tests/gemini-dom.test.js     (the PowerShell suite calls this)
//
// There is no DOM here, so this file builds the smallest possible stand-in: an
// element is a plain object with `tagName`, `classList`, `getAttribute`,
// `childNodes` and `querySelectorAll`, and `getComputedStyle` hands back the
// display/white-space values a test sets. Nothing here talks to a browser, a
// page or a network: the whole point is that the adapter's decisions are pure
// functions of the DOM it is given.

const fs = require('fs');
const path = require('path');
const pageText = require(path.join(__dirname, '..', 'templates', 'page-text.js'));

const ADAPTER_PATH = path.join(__dirname, '..', 'templates', 'gemini-dom.read.js');
const ADAPTER_SOURCE = fs.readFileSync(ADAPTER_PATH, 'utf8');

// ------------------------------------------------------------ mini DOM ------

function parseCompound(compound) {
    const spec = { tag: null, classes: [], attributes: [] };
    let rest = String(compound).trim();
    const tagMatch = rest.match(/^[a-zA-Z][a-zA-Z0-9-]*/);
    if (tagMatch) {
        spec.tag = tagMatch[0].toUpperCase();
        rest = rest.slice(tagMatch[0].length);
    }
    const classRegex = /\.([A-Za-z0-9_-]+)/g;
    let classMatch;
    while ((classMatch = classRegex.exec(rest)) !== null) { spec.classes.push(classMatch[1]); }
    const attrRegex = /\[([A-Za-z0-9_:-]+)(?:([*^$]?=)"([^"]*)")?\]/g;
    let attrMatch;
    while ((attrMatch = attrRegex.exec(rest)) !== null) {
        spec.attributes.push({ name: attrMatch[1], op: attrMatch[2] || null, value: attrMatch[3] === undefined ? null : attrMatch[3] });
    }
    return spec;
}

function matchesCompound(el, compound) {
    const spec = parseCompound(compound);
    if (spec.tag && String(el.tagName).toUpperCase() !== spec.tag) { return false; }
    for (const name of spec.classes) { if (!el.classList.contains(name)) { return false; } }
    for (const attribute of spec.attributes) {
        const value = el.getAttribute(attribute.name);
        if (value === null || value === undefined) { return false; }
        if (attribute.op === '=' && String(value) !== attribute.value) { return false; }
        if (attribute.op === '*=' && String(value).indexOf(attribute.value) < 0) { return false; }
    }
    return true;
}

function matchesSelector(el, selector) {
    const parts = String(selector).trim().split(/\s+/);
    if (!matchesCompound(el, parts[parts.length - 1])) { return false; }
    let index = parts.length - 2;
    let ancestor = el.parentElement;
    while (index >= 0 && ancestor) {
        if (matchesCompound(ancestor, parts[index])) { index--; }
        ancestor = ancestor.parentElement;
    }
    return index < 0;
}

function queryAll(root, selector) {
    const wanted = String(selector).split(',').map(part => part.trim()).filter(part => part !== '');
    const found = [];
    const walk = el => {
        for (const child of el.children) {
            if (wanted.some(part => matchesSelector(child, part))) { found.push(child); }
            walk(child);
        }
    };
    walk(root);
    return found;
}

function element(tag, options = {}, attributes = {}) {
    const el = {
        nodeType: 1,
        tagName: String(tag).toUpperCase(),
        childNodes: [],
        parentElement: null,
        innerText: options.innerText === undefined ? '' : options.innerText,
        hidden: options.hidden === true,
        offsetParent: options.hidden === true ? null : {},
        value: options.value,
        disabled: options.disabled === true,
        classes: options.classes || [],
        _attributes: attributes,
        _display: options.display || 'block',
        _whiteSpace: options.whiteSpace || 'normal',
        _visibility: options.visibility || 'visible',
        _listStyleType: options.listStyleType === undefined ? '' : options.listStyleType,
        classList: {
            contains(name) { return el.classes.indexOf(name) >= 0; },
            add(name) { if (el.classes.indexOf(name) < 0) { el.classes.push(name); } },
        },
        getAttribute(name) { return Object.prototype.hasOwnProperty.call(el._attributes, name) ? el._attributes[name] : null; },
        getClientRects() { return options.hidden === true ? [] : [{}]; },
        contains(node) {
            let current = node;
            while (current) {
                if (current === el) { return true; }
                current = current.parentElement;
            }
            return false;
        },
        matches(selector) { return matchesSelector(el, selector); },
        querySelectorAll(selector) { return queryAll(el, selector); },
        querySelector(selector) { const hit = queryAll(el, selector); return hit.length > 0 ? hit[0] : null; },
        get children() { return el.childNodes.filter(child => child.nodeType === 1); },
    };
    // `innerText` is what the page renders; the same words as a text node are
    // what the boundary walk sees when the page cannot render the element.
    if (typeof el.innerText === 'string' && el.innerText !== '') {
        append(el, { nodeType: 3, nodeValue: el.innerText, parentElement: el });
    }
    return el;
}

function text(value) {
    return { nodeType: 3, nodeValue: value, parentElement: null };
}

function append(parent, ...children) {
    for (const child of children) {
        child.parentElement = parent;
        parent.childNodes.push(child);
    }
    return parent;
}

function makeDocument(roots) {
    const html = element('html');
    for (const root of roots) { append(html, root); }
    return {
        querySelectorAll(selector) { return queryAll(html, selector); },
        querySelector(selector) { const hit = queryAll(html, selector); return hit.length > 0 ? hit[0] : null; },
    };
}

global.getComputedStyle = el => ({
    display: el && el._display ? el._display : 'block',
    whiteSpace: el && el._whiteSpace ? el._whiteSpace : 'normal',
    visibility: el && el._visibility ? el._visibility : 'visible',
    listStyleType: el && el._listStyleType ? el._listStyleType : '',
});

// The adapter is one expression; give it the two globals a page gives it.
function readPage(documentLike) {
    const run = new Function('document', 'getComputedStyle', 'return (' + ADAPTER_SOURCE + ');');
    const raw = run(documentLike, global.getComputedStyle);
    return JSON.parse(raw);
}

// One assistant turn as Gemini renders it: the answer inside `message-content`,
// occasionally next to a reasoning block that reuses the answer's own class.
function assistantTurn(answerText, options = {}) {
    const turn = element('model-response');
    if (options.withThoughts) {
        const thoughts = element('model-thoughts', { classes: ['thoughts'] });
        const thoughtBody = element('div', { classes: ['markdown'], innerText: options.thoughtText || 'internal reasoning' });
        append(thoughts, thoughtBody);
        append(turn, thoughts);
    }
    const content = options.contentTag === undefined ? 'message-content' : options.contentTag;
    if (content) {
        const node = element(content, { innerText: answerText, classes: content === 'message-content' ? [] : ['markdown'] });
        append(turn, node);
    }
    if (options.withActions !== false) { append(turn, element('message-actions')); }
    if (options.stopButton) {
        const stop = element('button', { hidden: options.stopHidden === true }, { 'aria-label': 'Stop' });
        append(turn, stop);
    }
    return turn;
}

function userTurn(prompt, options = {}) {
    const turn = element('user-query');
    if (options.withQueryText) {
        append(turn, element('div', { classes: ['query-text'], innerText: prompt }));
    }
    else {
        turn.innerText = prompt;
    }
    return turn;
}

// ------------------------------------------------------------ harness -------
let passed = 0;
const failures = [];

function check(name, fn) {
    try {
        fn();
        passed++;
        console.log('PASS  ' + name);
    }
    catch (error) {
        failures.push(name + ' :: ' + error.message);
        console.log('FAIL  ' + name);
        console.log('      ' + error.message);
    }
}

function fail(message) { throw new Error(message); }

function assertEqual(expected, actual, label) {
    const a = JSON.stringify(expected);
    const b = JSON.stringify(actual);
    if (a !== b) { fail((label ? label + ': ' : '') + 'expected ' + a + ' got ' + b); }
}

function assertTrue(value, label) {
    if (!value) { fail('expected true: ' + label); }
}

// --------------------------------------------------------------- tests ------

check('model: turns and answers come back in conversation order, one answer per turn', () => {
    const doc = makeDocument([
        userTurn('first question', { withQueryText: true }),
        assistantTurn('first answer'),
        userTurn('second question', { withQueryText: true }),
        assistantTurn('second answer'),
    ]);
    const model = readPage(doc);
    assertEqual(['first question', 'second question'], model.turns.map(turn => turn.text), 'turns');
    assertEqual(['first answer', 'second answer'], model.answers.map(answer => answer.text), 'answers');
    assertEqual([0, 1], model.answerTurns, 'answerTurns');
    assertEqual(2, model.diagnostics.paired, 'paired');
});

check('model: an answer without its own content node still reads its turn text', () => {
    const doc = makeDocument([
        userTurn('question', { withQueryText: true }),
        (() => { const turn = element('model-response', { innerText: 'bare answer' }); return turn; })(),
    ]);
    const model = readPage(doc);
    assertEqual(['bare answer'], model.answers.map(answer => answer.text), 'answers');
});

check('reasoning: a thinking block that reuses the answer class never leaks into the answer', () => {
    const doc = makeDocument([
        userTurn('question', { withQueryText: true }),
        assistantTurn('the real answer', { withThoughts: true, thoughtText: 'internal reasoning', contentTag: null }),
    ]);
    // No message-content at all: the .markdown fallback must skip the reasoning copy.
    const model = readPage(doc);
    assertEqual('', model.answers[0].text === undefined ? '' : model.answers[0].text, 'the answer is not the reasoning block');
    assertEqual([], model.answers[0].blocks || [], 'nothing was taken from the reasoning block');
});

check('reasoning: with both nodes present only the final answer is read', () => {
    const doc = makeDocument([
        userTurn('question', { withQueryText: true }),
        assistantTurn('the real answer', { withThoughts: true, thoughtText: 'internal reasoning' }),
    ]);
    const model = readPage(doc);
    assertEqual('the real answer', model.answers[0].text, 'answers');
});

check('completion: no stop control and an action bar means the page reports completion', () => {
    const doc = makeDocument([
        userTurn('question', { withQueryText: true }),
        assistantTurn('finished answer'),
    ]);
    const model = readPage(doc);
    assertEqual(false, model.streaming, 'streaming');
    assertEqual(true, model.complete, 'complete');
});

check('completion: a visible stop control means still generating', () => {
    const doc = makeDocument([
        userTurn('question', { withQueryText: true }),
        assistantTurn('partial answer', { stopButton: true }),
    ]);
    const model = readPage(doc);
    assertEqual(true, model.streaming, 'streaming');
    assertEqual(false, model.complete, 'complete');
});

check('completion: a localized stop button with no aria-label still means generating', () => {
    // Measured live: an enabled, displayed button reading 停止回答, no usable
    // aria-label, and a selector-only stop slot therefore saw nothing.
    const turn = assistantTurn('partial answer', { withActions: false });
    append(turn, element('button', { innerText: '停止回答' }));
    const doc = makeDocument([userTurn('question', { withQueryText: true }), turn]);
    const model = readPage(doc);
    assertEqual(true, model.streaming, 'streaming');
    assertEqual(false, model.complete, 'complete');
    assertTrue(model.diagnostics.stopControls >= 1, 'the control is counted');
    assertTrue(model.diagnostics.stopByText >= 1, 'and it was found by its own words');
});

check('completion: a disabled or hidden localized stop button is not a generating state', () => {
    const disabled = assistantTurn('finished answer');
    append(disabled, element('button', { innerText: '停止回答', disabled: true }));
    const disabledModel = readPage(makeDocument([userTurn('question', { withQueryText: true }), disabled]));
    assertEqual(false, disabledModel.streaming, 'disabled is not generating');
    assertEqual(0, disabledModel.diagnostics.stopControls, 'and is not counted');

    const hidden = assistantTurn('finished answer');
    append(hidden, element('button', { innerText: '停止回答', hidden: true }));
    const hiddenModel = readPage(makeDocument([userTurn('question', { withQueryText: true }), hidden]));
    assertEqual(false, hiddenModel.streaming, 'hidden is not generating');
});

check('pending: a completed old answer never makes the newest turn look complete', () => {
    // The live failure: one completed old answer with its action bar, a newer
    // question with no answer yet, and a preflight that read complete=true.
    const doc = makeDocument([
        userTurn('the old question', { withQueryText: true }),
        assistantTurn('the old, finished answer'),
        userTurn('the question being answered now', { withQueryText: true }),
    ]);
    const model = readPage(doc);
    assertEqual(2, model.turns.length, 'two turns');
    assertEqual(1, model.answers.length, 'one answer, and it belongs to the older turn');
    assertEqual(true, model.pendingTurn, 'the newest turn is pending');
    assertEqual(null, model.complete, 'so no completion is claimed');
});

check('pending: while generating, the pending turn is reported incomplete, not unknown', () => {
    const turn = assistantTurn('the old, finished answer');
    const doc = makeDocument([
        userTurn('the old question', { withQueryText: true }),
        turn,
        userTurn('the question being answered now', { withQueryText: true }),
        element('button', { innerText: '停止回答' }),
    ]);
    const model = readPage(doc);
    assertEqual(true, model.pendingTurn, 'pending');
    assertEqual(true, model.streaming, 'generating');
    assertEqual(false, model.complete, 'incomplete while generating');
});

check('pending: once the newest turn has its own answer, completion is decided normally', () => {
    const doc = makeDocument([
        userTurn('the old question', { withQueryText: true }),
        assistantTurn('the old, finished answer'),
        userTurn('the question being answered now', { withQueryText: true }),
        assistantTurn('the new answer'),
    ]);
    const model = readPage(doc);
    assertEqual(false, model.pendingTurn, 'nothing pending');
    assertEqual(true, model.complete, 'the newest answer is finished');
});

check('completion: a hidden stop control is not a generating state', () => {
    const doc = makeDocument([
        userTurn('question', { withQueryText: true }),
        assistantTurn('finished answer', { stopButton: true, stopHidden: true }),
    ]);
    const model = readPage(doc);
    assertEqual(false, model.streaming, 'streaming');
    assertEqual(true, model.complete, 'complete');
});

check('completion: a page with no action bar anywhere reports no signal instead of guessing', () => {
    const doc = makeDocument([
        userTurn('question', { withQueryText: true }),
        assistantTurn('finished answer', { withActions: false }),
    ]);
    const model = readPage(doc);
    assertEqual(null, model.complete, 'complete is unknown, not false');
    assertEqual(false, model.streaming, 'streaming');
});

check('lines: an off-screen message is rebuilt from its own block boundaries', () => {
    const list = element('ol');
    append(list, element('li', { innerText: 'one' }), element('li', { innerText: 'two' }));
    const first = element('p', { innerText: 'intro paragraph' });
    const offset = element('message-content');
    append(offset, first, list);
    const turn = element('model-response');
    append(turn, offset);
    append(turn, element('message-actions'));
    const doc = makeDocument([userTurn('question', { withQueryText: true }), turn]);

    const model = readPage(doc);
    assertEqual(undefined, model.answers[0].text, 'no rendered text is claimed');
    // The list keeps the numbering the page actually shows.
    assertEqual(['intro paragraph', '1. one', '2. two'], model.answers[0].blocks, 'blocks');
});

check('lines: the boundary rule matches templates/page-text.js on the same DOM', () => {
    // No list here on purpose: this case is about the duplicated line-boundary
    // rule, so it must produce exactly what the published helper produces.
    const content = element('message-content');
    const paragraph = element('p');
    append(paragraph, { nodeType: 3, nodeValue: 'first paragraph', parentElement: paragraph });
    const span = element('span');
    append(span, { nodeType: 3, nodeValue: 'second   line', parentElement: span });
    append(content, paragraph, element('br'), span);
    const turn = element('model-response');
    append(turn, content);

    const adapter = readPage(makeDocument([turn]));
    assertEqual(pageText.blocksOf(content), adapter.answers[0].blocks, 'same lines as the published helper');
});

// A list marker is visible text. These cases pin the rule measured live: an
// ordered list whose numbering comes from a CSS counter still renders 1., 2., 3.

function listAnswer(listEl) {
    const content = element('message-content');
    append(content, listEl);
    const turn = element('model-response');
    append(turn, content);
    return readPage(makeDocument([turn])).answers[0];
}

function listOf(tag, items, options = {}, attributes = {}) {
    const list = element(tag, options, attributes);
    for (const item of items) {
        const li = element('li', {}, item.attributes || {});
        append(li, { nodeType: 3, nodeValue: item.text, parentElement: li });
        append(list, li);
    }
    return list;
}

check('lists: an ordered list keeps the numbers the page renders with CSS counters', () => {
    // Measured live: list-style-type none, empty ::marker, numbers from
    // counter(list-item) in ::before.
    const answer = listAnswer(listOf('ol', [{ text: 'alpha' }, { text: 'beta' }, { text: 'gamma' }], { listStyleType: 'none' }));
    assertEqual(['1. alpha', '2. beta', '3. gamma'], answer.blocks, 'numbered as rendered');
});

check('lists: an unordered list is never numbered', () => {
    const answer = listAnswer(listOf('ul', [{ text: 'alpha' }, { text: 'beta' }]));
    assertEqual(['alpha', 'beta'], answer.blocks, 'bullets carry no text to copy, and none is invented');
});

check('lists: an item that already carries its own index is not numbered twice', () => {
    const answer = listAnswer(listOf('ol', [{ text: '1. alpha' }, { text: '2. beta' }]));
    assertEqual(['1. alpha', '2. beta'], answer.blocks, 'no doubling');
});

check('lists: an <ol start> and an <li value> are honoured', () => {
    const started = listAnswer(listOf('ol', [{ text: 'alpha' }, { text: 'beta' }], {}, { start: '4' }));
    assertEqual(['4. alpha', '5. beta'], started.blocks, 'start attribute');
    const valued = listAnswer((() => {
        const list = element('ol');
        const first = element('li', {}, { value: '7' });
        append(first, { nodeType: 3, nodeValue: 'alpha', parentElement: first });
        const second = element('li');
        append(second, { nodeType: 3, nodeValue: 'beta', parentElement: second });
        append(list, first, second);
        return list;
    })());
    assertEqual(['7. alpha', '8. beta'], valued.blocks, 'explicit item value');
});

check('lists: a lettered ordered list is left alone rather than given decimals', () => {
    const answer = listAnswer(listOf('ol', [{ text: 'alpha' }, { text: 'beta' }], { listStyleType: 'lower-alpha' }));
    assertEqual(['alpha', 'beta'], answer.blocks, 'its own letters are not reproducible, so nothing is invented');
});

check('lists: text around a list keeps its order', () => {
    const content = element('message-content');
    const intro = element('p');
    append(intro, { nodeType: 3, nodeValue: 'here are the items:', parentElement: intro });
    append(content, intro, listOf('ol', [{ text: 'alpha' }, { text: 'beta' }]));
    const turn = element('model-response');
    append(turn, content);
    const answer = readPage(makeDocument([turn])).answers[0];
    assertEqual(['here are the items:', '1. alpha', '2. beta'], answer.blocks, 'reading order');
});
check('tiers: a degraded selector is reported, so DOM drift is visible', () => {
    const query = element('div', { classes: ['query-text'], innerText: 'question' });
    const response = element('div', { classes: ['response-container'], innerText: 'answer' });
    const doc = makeDocument([query, response]);
    const model = readPage(doc);
    assertEqual(['gemini.user.query_text', 'gemini.turn.response_container'], model.diagnostics.degraded, 'degraded');
    assertEqual(['answer'], model.answers.map(answer => answer.text), 'answers');
});

check('tiers: a page with nothing recognisable reports zero hits and an empty model', () => {
    const doc = makeDocument([element('div', { innerText: 'a page that is not a chat' })]);
    const model = readPage(doc);
    assertEqual([], model.turns, 'turns');
    assertEqual([], model.answers, 'answers');
    assertEqual(0, model.diagnostics.slots.answers, 'answer slot hits');
    assertEqual(null, model.complete, 'complete');
});

check('send: a disabled send control under text is a diagnostic, never a quota verdict', () => {
    const editor = element('rich-textarea');
    append(editor, element('div', { classes: ['ql-editor'], innerText: 'typed text' }, { role: 'textbox' }));
    const sendButton = element('button', { disabled: true }, { 'data-test-id': 'send-button' });
    const doc = makeDocument([editor, sendButton]);
    const model = readPage(doc);
    assertEqual('ok', model.send.status, 'status is never quota from wording or a disabled control');
    assertEqual('send_control_disabled_with_text_in_the_composer', model.send.detail, 'detail');
});

check('send: an idle page reports no hint at all', () => {
    const editor = element('rich-textarea');
    append(editor, element('div', { classes: ['ql-editor'], innerText: '' }, { role: 'textbox' }));
    const doc = makeDocument([editor, element('button', {}, { 'data-test-id': 'send-button' })]);
    const model = readPage(doc);
    assertEqual('ok', model.send.status, 'status');
    assertEqual('', model.send.detail, 'detail');
});

check('send: a visible error surface is reported as a diagnostic only', () => {
    const doc = makeDocument([element('mat-snack-bar-container')]);
    const model = readPage(doc);
    assertEqual('ok', model.send.status, 'status');
    assertEqual('an_error_surface_is_visible_on_the_page', model.send.detail, 'detail');
});

check('privacy: the adapter reads the DOM only, and intercepts nothing', () => {
    const banned = ['document.cookie', 'localStorage', 'sessionStorage', 'WebSocket', 'XMLHttpRequest', 'fetch(', 'navigator.clipboard', 'indexedDB'];
    for (const token of banned) {
        if (ADAPTER_SOURCE.indexOf(token) >= 0) { fail('the adapter must not reference ' + token); }
    }
    if (/[A-Za-z]:\\\\Users\\\\/.test(ADAPTER_SOURCE)) { fail('the adapter must not name a local path'); }
    if (/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/.test(ADAPTER_SOURCE)) { fail('the adapter must not name an address'); }
});

check('privacy: the adapter reports counts and slots, never the text it read', () => {
    const doc = makeDocument([
        userTurn('a private question', { withQueryText: true }),
        assistantTurn('a private answer'),
    ]);
    const model = readPage(doc);
    const diagnostics = JSON.stringify(model.diagnostics);
    assertTrue(diagnostics.indexOf('private') < 0, 'diagnostics hold no page text');
});

console.log('');
if (failures.length > 0) {
    console.log('failed ' + failures.length + ', passed ' + passed);
    for (const failure of failures) { console.log('  - ' + failure); }
    process.exit(1);
}
console.log('passed ' + passed + ', failed 0');
