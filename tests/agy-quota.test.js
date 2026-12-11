// Behaviour test for templates/agy-quota.read.js: the turn-scoped limit card
// read the tracked trial uses when a destination sets
// `observe.quota.classifier: "agy-quota-card"`.
//
// Run: node tests/agy-quota.test.js     (the PowerShell suite calls this)
//
// No browser and no page: an element is a plain object with `tagName`,
// `getAttribute`, `innerText`, `classList` and `querySelectorAll`, and the two
// selector tokens in the shipped expression are substituted exactly the way the
// module substitutes them. Everything the classifier decides is a pure function
// of the DOM it is handed, which is what makes the falseness of a page-wide scan
// testable.

const fs = require('fs');
const path = require('path');

const CLASSIFIER_PATH = path.join(__dirname, '..', 'templates', 'agy-quota.read.js');
const CLASSIFIER_SOURCE = fs.readFileSync(CLASSIFIER_PATH, 'utf8');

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
        innerText: options.innerText === undefined ? '' : options.innerText,
        classes: options.classes || [],
        _attributes: attributes,
        classList: { contains(name) { return el.classes.indexOf(name) >= 0; } },
        getAttribute(name) { return Object.prototype.hasOwnProperty.call(el._attributes, name) ? el._attributes[name] : null; },
        querySelectorAll(selector) { return queryAll(el, selector); },
        get children() { return el.childNodes.filter(child => child.nodeType === 1); },
    };
    return el;
}

function append(parent, ...children) {
    for (const child of children) { child.parentElement = parent; parent.childNodes.push(child); }
    return parent;
}

function makeDocument(roots) {
    const html = element('html');
    for (const root of roots) { append(html, root); }
    return { querySelectorAll(selector) { return queryAll(html, selector); } };
}

// The module substitutes the two tokens with JSON string literals; do the same,
// so the substitution contract itself is exercised.
function expression(answerSelector, bannerSelector, modelSelector) {
    return CLASSIFIER_SOURCE
        .replace("'__ANSWER_SELECTOR__'", JSON.stringify(answerSelector === undefined ? '__ANSWER_SELECTOR__' : answerSelector))
        .replace("'__BANNER_SELECTOR__'", JSON.stringify(bannerSelector === undefined ? '' : bannerSelector))
        .replace("'__MODEL_SELECTOR__'", JSON.stringify(modelSelector === undefined ? '' : modelSelector));
}

function readQuota(documentLike, answerSelector, bannerSelector, modelSelector) {
    const run = new Function('document', 'return (' + expression(answerSelector, bannerSelector, modelSelector) + ');');
    return JSON.parse(run(documentLike));
}

// --------------------------------------------------------- page shapes ------

const CARD_TEXT = 'Error\nYou reached your 5-hour third-party usage limit\nResets in 3 hours\nModel: synthetic-model-one';
const CARD_TEXT_NO_MODEL = 'Error\nYou reached your 5-hour third-party usage limit\nResets in 3 hours';

function answerTurn(options = {}) {
    const turn = element('div', { classes: ['answer'] });
    if (options.answerText) { append(turn, element('div', { classes: ['body'], innerText: options.answerText })); }
    if (options.cardText) {
        append(turn, element('div', { innerText: options.cardText }, { role: 'button' }));
    }
    return turn;
}

function banner(text) {
    return element('div', { classes: ['banner'], innerText: text }, { role: 'status' });
}

// ------------------------------------------------------------ harness -------
let passed = 0;
const failures = [];

function check(name, fn) {
    try { fn(); passed++; console.log('PASS  ' + name); }
    catch (error) { failures.push(name + ' :: ' + error.message); console.log('FAIL  ' + name); console.log('      ' + error.message); }
}

function fail(message) { throw new Error(message); }

function assertEqual(expected, actual, label) {
    const a = JSON.stringify(expected);
    const b = JSON.stringify(actual);
    if (a !== b) { fail((label ? label + ': ' : '') + 'expected ' + a + ' got ' + b); }
}

function assertTrue(value, label) { if (!value) { fail('expected true: ' + label); } }

// --------------------------------------------------------------- tests ------

check('card: a limit card inside the newest answer is reported, with its reset window', () => {
    const doc = makeDocument([answerTurn({ answerText: 'an older answer' }), answerTurn({ cardText: CARD_TEXT })]);
    const quota = readQuota(doc, '.answer', '');
    assertEqual(true, quota.present, 'present');
    assertEqual('third_party_usage_limit', quota.kind, 'kind');
    assertEqual(1, quota.index, 'the newest answer is the one examined');
    assertEqual(2, quota.answers, 'how many answers the page had');
    assertEqual('3 hours', quota.resetIn, 'reset window');
    assertEqual('synthetic-model-one', quota.model, 'labelled model');
    assertEqual('newest_answer', quota.scope, 'scope');
});

check('card: an older card is invisible, because only the newest answer is read', () => {
    // The measured page still shows yesterday's card. The newest answer is a
    // real answer, so the classifier must report no card at all.
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT }), answerTurn({ answerText: 'a normal answer' })]);
    const quota = readQuota(doc, '.answer', '');
    assertEqual(false, quota.present, 'present');
    assertEqual('no_card_in_newest_answer', quota.reason, 'reason');
});

check('card: an old unrelated card on the same page never supplies the current facts', () => {
    // The exact situation the live page showed while preparing: yesterday's card
    // is still rendered, and today's turn has its own. Only the newest card may
    // be reported, and only its own reset window may come back.
    const OLD_CARD = 'Error\nYou reached your 5-hour third-party usage limit\nResets in 9 days\nModel: synthetic-model-old';
    const doc = makeDocument([answerTurn({ cardText: OLD_CARD }), answerTurn({ cardText: CARD_TEXT })]);
    const quota = readQuota(doc, '.answer', '');
    assertEqual(true, quota.present, 'present');
    assertEqual(1, quota.index, 'the newest answer is the one that answered');
    assertEqual('3 hours', quota.resetIn, 'the current reset window, never the old one');
    assertEqual('synthetic-model-one', quota.model, 'the current model, never the old one');
});

check('card: ordinary answer text that mentions a limit is never a card', () => {
    const doc = makeDocument([answerTurn({ answerText: 'I hit the rate limit three times, then reached the goal.' })]);
    const quota = readQuota(doc, '.answer', '');
    assertEqual(false, quota.present, 'present');
});

check('card: a card that does not begin with the error label is not taken', () => {
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT.replace(/^Error\s*/, 'Notice: ') })]);
    const quota = readQuota(doc, '.answer', '');
    assertEqual(false, quota.present, 'present');
});

check('card: the right words in an element with no error role are not a card', () => {
    const turn = element('div', { classes: ['answer'] });
    // The same text, but as a plain paragraph: no role, no card.
    append(turn, element('p', { innerText: CARD_TEXT }));
    const quota = readQuota(makeDocument([turn]), '.answer', '');
    assertEqual(false, quota.present, 'present');
});

check('card: an answer-length blob is not a card, even with the right opening', () => {
    const long = CARD_TEXT + '\n' + 'filler sentence about the same subject. '.repeat(20);
    const doc = makeDocument([answerTurn({ cardText: long })]);
    const quota = readQuota(doc, '.answer', '');
    assertEqual(false, quota.present, 'present');
});

check('card: a page with no answer container says so instead of scanning the page', () => {
    const quota = readQuota(makeDocument([element('div', { innerText: CARD_TEXT }, { role: 'button' })]), '.answer', '');
    assertEqual(false, quota.present, 'present');
    assertEqual(0, quota.answers, 'answers');
    assertEqual('no_answer_container', quota.reason, 'reason');
});

check('card: an unsubstituted selector is refused, never treated as a wildcard', () => {
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT })]);
    const quota = readQuota(doc);
    assertEqual(false, quota.present, 'present');
    assertEqual('no_answer_selector', quota.reason, 'reason');
    assertTrue(quota.answers === 0, 'nothing was scanned');
});

check('banner: it corroborates a matched card only, and only for model and reset', () => {
    const cardOnly = 'Error\nYou reached your 5-hour third-party usage limit';

    // No card: a banner alone proves nothing.
    const clean = makeDocument([answerTurn({ answerText: 'a normal answer' }), banner('Resets in 3 hours. Model: synthetic-model-one')]);
    const cleanQuota = readQuota(clean, '.answer', '.banner');
    assertEqual(false, cleanQuota.present, 'a banner alone is not a card');
    assertEqual('', cleanQuota.resetIn, 'and it is not read for fields');

    // Card matched, so the banner may fill what the card left out.
    const matched = makeDocument([answerTurn({ cardText: cardOnly }), banner('Resets in 3 hours. Model: synthetic-model-one')]);
    const matchedQuota = readQuota(matched, '.answer', '.banner');
    assertEqual(true, matchedQuota.present, 'present');
    assertEqual('3 hours', matchedQuota.resetIn, 'reset from the banner');
    assertEqual('synthetic-model-one', matchedQuota.model, 'model from the banner');
});

check('privacy: no card text is returned, and a captured field is dropped when it looks like an address', () => {
    const card = 'Error\nYou reached your 5-hour third-party usage limit\nResets in 3 hours\nModel: model@handle';
    const doc = makeDocument([answerTurn({ cardText: card })]);
    const quota = readQuota(doc, '.answer', '');
    const serialised = JSON.stringify(quota);
    assertTrue(serialised.indexOf('5-hour') < 0, 'the card text is not returned');
    assertEqual('', quota.model, 'an address-shaped field is dropped');
    assertEqual('3 hours', quota.resetIn, 'the rest is kept');
});

check('reset: a frozen relative countdown is reported as relative, never as the time left', () => {
    // The card's own "Resets in 3 hours" is text from the moment the error
    // appeared. It may be hours old on a page nobody has reloaded.
    const quota = readQuota(makeDocument([answerTurn({ cardText: CARD_TEXT_NO_MODEL })]), '.answer', '');
    assertEqual('3 hours', quota.resetIn, 'the card text is reported');
    assertEqual('', quota.resetAt, 'no absolute stamp was invented');
    assertEqual('relative', quota.resetBasis, 'and it is labelled as relative');
});

check('reset: an absolute stamp from the banner wins over the frozen countdown', () => {
    const doc = makeDocument([
        answerTurn({ cardText: CARD_TEXT_NO_MODEL }),
        banner('Resets at 14:30'),
    ]);
    const quota = readQuota(doc, '.answer', '.banner');
    assertEqual('14:30', quota.resetAt, 'the absolute stamp');
    assertEqual('absolute', quota.resetBasis, 'absolute wins');
    assertEqual('3 hours', quota.resetIn, 'the frozen wording is still reported as what it is');
});

check('reset: a date and a time come back as one absolute stamp', () => {
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT_NO_MODEL }), banner('Limit reached. Resets on 2026-12-12 at 09:05')]);
    const quota = readQuota(doc, '.answer', '.banner');
    assertEqual('2026-12-12 at 09:05', quota.resetAt, 'date and time together');
    assertEqual('absolute', quota.resetBasis, 'basis');
});

check('reset: an unrelated timestamp on the page is not a reset', () => {
    // An error time is not a reset time. Only a reset label followed by a clock
    // time may be reported as the absolute one.
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT_NO_MODEL }), banner('Error at 2026-12-11T08:12:00Z')]);
    const quota = readQuota(doc, '.answer', '.banner');
    assertEqual('', quota.resetAt, 'no reset stamp');
    assertEqual('relative', quota.resetBasis, 'so the card wording is the only reset information');
});

check('model: the model comes from the page accessible name when it has one', () => {
    const bannerEl = element('div', { classes: ['banner'] }, { role: 'status' });
    append(bannerEl, element('button', { innerText: 'synthetic-model-two' }, { 'aria-label': 'Select model, current: synthetic-model-two' }));
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT_NO_MODEL }), bannerEl]);
    const quota = readQuota(doc, '.answer', '.banner');
    assertEqual('synthetic-model-two', quota.model, 'from the accessible name, not guessed');
});

check('model: an accessible name carrying an address is dropped, and unknown stays unknown', () => {
    const bannerEl = element('div', { classes: ['banner'] }, { role: 'status' });
    append(bannerEl, element('button', { innerText: 'x' }, { 'aria-label': 'Select model, current: name@handle' }));
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT_NO_MODEL }), bannerEl]);
    const quota = readQuota(doc, '.answer', '.banner');
    assertEqual('', quota.model, 'dropped rather than reported');
});

check('reset: the live wording "It will refresh on ..." is an absolute stamp, seconds kept', () => {
    // Measured live: the banner said exactly this shape rather than "resets at".
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT_NO_MODEL }), banner('Limit reached. It will refresh on 2026/12/11 22:30:00')]);
    const quota = readQuota(doc, '.answer', '.banner');
    assertEqual('2026/12/11 22:30:00', quota.resetAt, 'date, time and seconds');
    assertEqual('absolute', quota.resetBasis, 'basis');
});

check('model: the page-level model control is used when it is the only one', () => {
    // Measured live: the control sits outside both the answer and the banner.
    const control = element('button', { innerText: 'synthetic-model-three' }, { 'aria-label': 'Select model, current: synthetic-model-three' });
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT_NO_MODEL }), control]);
    const quota = readQuota(doc, '.answer', '');
    assertEqual('synthetic-model-three', quota.model, 'from the single page-level control');
});

check('model: two page-level model controls are never trusted', () => {
    // A duplicated or historical control could report a model that is no longer
    // in effect, so more than one means unknown.
    const first = element('button', { innerText: 'a' }, { 'aria-label': 'Select model, current: synthetic-model-one' });
    const second = element('button', { innerText: 'b' }, { 'aria-label': 'Select model, current: synthetic-model-two' });
    const doc = makeDocument([answerTurn({ cardText: CARD_TEXT_NO_MODEL }), first, second]);
    const quota = readQuota(doc, '.answer', '');
    assertEqual('', quota.model, 'unknown rather than a guess');
});

check('hygiene: the classifier reads the DOM only', () => {
    for (const token of ['document.cookie', 'localStorage', 'sessionStorage', 'WebSocket', 'XMLHttpRequest', 'fetch(', 'navigator.clipboard']) {
        if (CLASSIFIER_SOURCE.indexOf(token) >= 0) { fail('the classifier must not reference ' + token); }
    }
    if (/[A-Za-z]:\\\\Users\\\\/.test(CLASSIFIER_SOURCE)) { fail('the classifier must not name a local path'); }
});

console.log('');
if (failures.length > 0) {
    console.log('failed ' + failures.length + ', passed ' + passed);
    for (const failure of failures) { console.log('  - ' + failure); }
    process.exit(1);
}
console.log('passed ' + passed + ', failed 0');
