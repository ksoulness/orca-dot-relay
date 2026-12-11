// Behaviour test for templates/deepseek-dom.read.js: the DeepSeek-shaped page
// read the tracked trial uses when a destination opts in with
// `observe.adapter: "deepseek-dom"`.
//
// Run: node tests/deepseek-dom.test.js     (the PowerShell suite calls this)
//
// There is no DOM here, so this file builds the smallest stand-in that can
// express the one thing this adapter decides: which assistant message belongs to
// which rendered user turn. An element is a plain object with `tagName`,
// `classList`, `childNodes`, `contains` and `querySelectorAll`. Nothing talks to a
// browser, a page or a network.

const fs = require('fs');
const path = require('path');

const ADAPTER_PATH = path.join(__dirname, '..', 'templates', 'deepseek-dom.read.js');
const ADAPTER_SOURCE = fs.readFileSync(ADAPTER_PATH, 'utf8');

// ------------------------------------------------------------ mini DOM ------

function parseCompound(compound) {
    const spec = { tag: null, classes: [], attributes: [] };
    let rest = String(compound).trim();
    const tagMatch = rest.match(/^[a-zA-Z][a-zA-Z0-9-]*/);
    if (tagMatch) { spec.tag = tagMatch[0].toUpperCase(); rest = rest.slice(tagMatch[0].length); }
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

function queryAll(root, selector) {
    const wanted = String(selector).split(',').map(part => part.trim()).filter(part => part !== '');
    const found = [];
    const walk = el => {
        for (const child of el.children) {
            if (wanted.some(part => matchesCompound(child, part))) { found.push(child); }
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
        classes: options.classes ? options.classes.slice() : [],
        attributeMap: Object.assign({}, attributes),
        innerText: options.innerText === undefined ? '' : options.innerText,
        get children() { return el.childNodes.filter(child => child.nodeType === 1); },
        get textContent() {
            const own = typeof el.innerText === 'string' ? el.innerText : '';
            return own + el.children.map(child => child.textContent).join('');
        },
        classList: {
            contains(name) { return el.classes.indexOf(name) >= 0; },
            add(name) { if (el.classes.indexOf(name) < 0) { el.classes.push(name); } }
        },
        getAttribute(name) {
            if (name === 'class') { return el.classes.join(' '); }
            return Object.prototype.hasOwnProperty.call(el.attributeMap, name) ? el.attributeMap[name] : null;
        },
        contains(node) {
            if (node === el) { return true; }
            for (const child of el.childNodes) {
                if (child === node) { return true; }
                if (child.nodeType === 1 && child.contains(node)) { return true; }
            }
            return false;
        },
        querySelectorAll(selector) { return queryAll(el, selector); },
        querySelector(selector) { const hit = queryAll(el, selector); return hit.length ? hit[0] : null; }
    };
    if (options.innerText !== undefined && options.innerText !== '') {
        el.childNodes.push({ nodeType: 3, nodeValue: options.innerText, parentElement: el });
    }
    return el;
}

function append(parent, ...children) {
    for (const child of children) { child.parentElement = parent; parent.childNodes.push(child); }
    return parent;
}

function documentFrom(...children) {
    const root = element('body');
    append(root, ...children);
    return { querySelectorAll: selector => queryAll(root, selector) };
}

// The four shapes that matter are built from these two helpers.
const message = (...children) => append(element('div', { classes: ['ds-message', '_63c77b1'] }), ...children);
const answer = text => append(element('div', { classes: ['ds-markdown'] }), element('p', { innerText: text }));
const question = text => element('div', { innerText: text });

function readPage(documentLike) {
    const run = new Function('document', 'getComputedStyle', 'return (' + ADAPTER_SOURCE + ');');
    const raw = run(documentLike, () => ({ display: 'block', whiteSpace: 'normal' }));
    return JSON.parse(raw);
}

// ------------------------------------------------------------- tests -------

let passed = 0;
let failed = 0;
const failures = [];

function test(name, body) {
    try {
        body();
        passed++;
        console.log('PASS  ' + name);
    }
    catch (error) {
        failed++;
        failures.push(name + ' :: ' + error.message);
        console.log('FAIL  ' + name + ' :: ' + error.message);
    }
}

function equal(actual, expected, what) {
    const a = JSON.stringify(actual);
    const e = JSON.stringify(expected);
    if (a !== e) { throw new Error((what ? what + ': ' : '') + 'expected ' + e + ', got ' + a); }
}

function truthy(value, what) {
    if (!value) { throw new Error(what || 'expected a true value'); }
}

// The measured live shape of the round that found this defect: the user message
// that owned the opening answer had already been dropped from the DOM.
test('pairing: an answer rendered before any user message is dropped, never given turn 0', () => {
    const doc = documentFrom(
        append(message(), answer('older answer')),
        message(question('current question')),
        append(message(), answer('current answer'))
    );
    const page = readPage(doc);
    equal(page.turns, ['current question'], 'turns');
    equal(page.answers, ['current answer'], 'the stale answer is not reported at all');
    equal(page.answerTurns, [0], 'the one reported answer belongs to the one rendered turn');
    equal(page.diagnostics.answersDroppedBeforeFirstTurn, 1, 'the drop is counted');
    equal(page.diagnostics.answersUnpaired, 1, 'unpaired answers are counted');
});

test('regression: an old answer cannot be joined into a later reply', () => {
    // 100 numbered items in the stale answer, 70 in the current one: exactly the
    // shape whose handback came back as 171 lines holding two lists.
    const oldItems = Array.from({ length: 100 }, (_, i) => 'old item ' + (i + 1)).join('\n');
    const newItems = Array.from({ length: 70 }, (_, i) => 'new item ' + (i + 1)).join('\n');
    const doc = documentFrom(
        append(message(), answer(oldItems)),
        message(question('the current question')),
        append(message(), answer(newItems))
    );
    const page = readPage(doc);
    equal(page.answers.length, 1, 'one answer is reported, not two');
    equal(page.answerTurns, [0]);
    truthy(page.answers[0].indexOf('old item 1') < 0, 'the stale answer is not part of the reported answer');
    truthy(page.answers[0].indexOf('new item 70') >= 0, 'the current answer is reported whole');
    const joined = page.answers.filter((text, index) => page.answerTurns[index] >= 0).join('\n\n');
    equal(joined.split('\n').length, 70, 'the joined reply is the 70 lines of this turn only');
});

test('pairing: two answers in a row drop the later one, because its user node is gone', () => {
    const doc = documentFrom(
        message(question('first question')),
        append(message(), answer('answer to the first')),
        append(message(), answer('answer whose question node vanished'))
    );
    const page = readPage(doc);
    equal(page.turns, ['first question']);
    equal(page.answers, ['answer to the first'], 'only the answer that directly follows its own turn counts');
    equal(page.answerTurns, [0]);
    equal(page.diagnostics.answersDroppedUnpairedRun, 1);
});

test('pairing: a normal conversation keeps every answer on its own turn', () => {
    const doc = documentFrom(
        message(question('one')),
        append(message(), answer('first answer')),
        message(question('two')),
        append(message(), answer('second answer'))
    );
    const page = readPage(doc);
    equal(page.turns, ['one', 'two']);
    equal(page.answers, ['first answer', 'second answer']);
    equal(page.answerTurns, [0, 1], 'answers stay on their own turns');
    equal(page.diagnostics.answersUnpaired, 0);
});

test('pairing: an empty user message still occupies its turn', () => {
    const doc = documentFrom(
        message(question('')),
        append(message(), answer('answer to an empty question')),
        message(question('later question')),
        append(message(), answer('later answer'))
    );
    const page = readPage(doc);
    equal(page.turns.length, 2, 'the empty one is still a turn');
    equal(page.answerTurns, [0, 1], 'the later answer does not slide onto the earlier turn');
    equal(page.diagnostics.emptyTurnsSkipped, 1);
});

test('shape: answerTurns is always the same length as answers', () => {
    const doc = documentFrom(
        append(message(), answer('lonely answer')),
        message(question('a question')),
        append(message(), answer('its answer'))
    );
    const page = readPage(doc);
    equal(page.answerTurns.length, page.answers.length, 'the module drops a short pairing array as unknown');
    truthy(page.answerTurns.every(turn => typeof turn === 'number'), 'every reported answer carries a number');
});

test('signals: no completion or streaming claim is invented', () => {
    const doc = documentFrom(
        message(question('q')),
        append(message(), answer('a'))
    );
    const page = readPage(doc);
    truthy(page.complete === undefined, 'this page exposes no completion signal, so none is claimed');
    truthy(page.streaming === undefined, 'and no streaming claim either');
});

test('hygiene: the adapter reads the DOM only', () => {
    for (const forbidden of ['fetch(', 'XMLHttpRequest', 'document.cookie', 'localStorage', 'sessionStorage', 'WebSocket', 'indexedDB', 'eval(', 'postMessage']) {
        if (ADAPTER_SOURCE.indexOf(forbidden) >= 0) {
            throw new Error('adapter source mentions ' + forbidden);
        }
    }
});

test('shape: the expression is self-contained and returns a JSON string', () => {
    const run = new Function('document', 'getComputedStyle', 'return (' + ADAPTER_SOURCE + ');');
    const raw = run(documentFrom(), () => ({ display: 'block' }));
    if (typeof raw !== 'string') { throw new Error('expected a JSON string, got ' + typeof raw); }
    JSON.parse(raw);
});

console.log('');
console.log('passed ' + passed + ', failed ' + failed);
if (failed) {
    console.log('');
    for (const failure of failures) { console.log('  - ' + failure); }
    process.exitCode = 1;
}

