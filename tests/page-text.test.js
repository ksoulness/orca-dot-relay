// Behaviour test for templates/page-text.js: it must put a line break exactly
// where the renderer put one, and nowhere else.
//
// Run: node tests/page-text.test.js     (the PowerShell suite calls this)
//
// There is no DOM here, so this file builds the smallest possible stand-in: an
// element is a plain object with `tagName`, `childNodes` and the handful of style
// values the helper reads, and `getComputedStyle` is a function that hands those
// values back. That is enough to prove the boundary rule, which is the only thing
// the helper decides.

const path = require('path');
const { blocksOf, messageOf, listBlockOf, summaryBlocksOf } = require(path.join(__dirname, '..', 'templates', 'page-text.js'));

// The smallest stand-in for an element: the tags, the attributes and the few
// style values the helper reads, plus `children`, `getAttribute` and a very
// small `querySelector` (only the "is there a list in here" question is asked).
const elementPrototype = {
    get children() { return this.childNodes.filter(child => child.nodeType === 1); },
    getAttribute(name) { return name in this._attributes ? this._attributes[name] : null; },
    querySelector(selector) {
        const wanted = String(selector).split(',').map(part => part.trim().toLowerCase());
        const search = el => {
            for (const child of el.children) {
                if (wanted.includes(String(child.tagName).toLowerCase())) { return child; }
                const deeper = search(child);
                if (deeper) { return deeper; }
            }
            return null;
        };
        return search(this);
    },
};

function node(tag, options = {}, attributes = {}) {
    const element = Object.create(elementPrototype);
    element.nodeType = 1;
    element.tagName = String(tag).toUpperCase();
    element.childNodes = [];
    element.parentElement = null;
    element.innerText = options.innerText === undefined ? '' : options.innerText;
    element._display = options.display || 'block';
    element._whiteSpace = options.whiteSpace || 'normal';
    element._visibility = options.visibility || 'visible';
    element._attributes = attributes;
    return element;
}

function txt(value) {
    return { nodeType: 3, nodeValue: value, parentElement: null };
}

function add(parent, ...children) {
    for (const child of children) {
        child.parentElement = parent;
        parent.childNodes.push(child);
    }
    return parent;
}

global.getComputedStyle = element => ({
    display: element && element._display ? element._display : 'block',
    whiteSpace: element && element._whiteSpace ? element._whiteSpace : 'normal',
    visibility: element && element._visibility ? element._visibility : 'visible',
});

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

function assertEqual(expected, actual, label) {
    const a = JSON.stringify(expected);
    const b = JSON.stringify(actual);
    if (a !== b) { throw new Error((label ? label + ': ' : '') + 'expected ' + a + ' got ' + b); }
}

// 1. The bug itself: a numbered list whose items are block elements and whose
//    text nodes sit directly inside them must come back as one line per item,
//    not as one glued line.
check('a list of block items is one line per item', () => {
    const list = node('div', { display: 'block' });
    for (let i = 1; i <= 70; i++) {
        add(list, add(node('div', { display: 'block' }), txt(`第${i}项：条目${i}`)));
    }
    const lines = blocksOf(list);
    assertEqual(70, lines.length, 'line count');
    assertEqual('第1项：条目1', lines[0], 'first line');
    assertEqual('第70项：条目70', lines[69], 'last line');
});

// 2. Inline content is not a line boundary: the words stay on one line and the
//    spaces the source had collapse to single spaces, exactly as a renderer does.
check('inline elements stay on one line with single spaces', () => {
    const block = node('p', { display: 'block' });
    add(block, txt('CHECK-FIRST '), add(node('span', { display: 'inline' }), txt('第1项')), txt('：'), add(node('em', { display: 'inline' }), txt('完成')), txt('\n'));
    assertEqual(['CHECK-FIRST 第1项：完成'], blocksOf(block));
});

// 3. A <br> is a boundary.
check('a br splits the line', () => {
    const block = node('div', { display: 'block' });
    add(block, txt('first'), node('br', { display: 'inline' }), txt('second'));
    assertEqual(['first', 'second'], blocksOf(block));
});

// 4. An empty block adds nothing: no blank line is invented.
check('empty blocks do not invent blank lines', () => {
    const block = node('div', { display: 'block' });
    add(block, add(node('div', { display: 'block' }), txt('one')), add(node('div', { display: 'block' })), add(node('div', { display: 'block' }), txt('two')));
    assertEqual(['one', 'two'], blocksOf(block));
});

// 5. Whitespace-only text between block elements is source formatting, not
//    layout: it must never become a line or a blank line.
check('source whitespace between blocks is ignored', () => {
    const block = node('div', { display: 'block' });
    add(block, txt('\n    '), add(node('div', { display: 'block' }), txt('alpha')), txt('\n    '), add(node('div', { display: 'block' }), txt('beta')), txt('\n'));
    assertEqual(['alpha', 'beta'], blocksOf(block));
});

// 6. Pre-formatted text keeps its own newlines; nothing is lost and nothing is
//    invented on top of them.
check('pre-wrapped text keeps its own newlines', () => {
    const block = node('div', { display: 'block', whiteSpace: 'pre-wrap' });
    add(block, txt('line one\nline two\nline three'));
    assertEqual(['line one', 'line two', 'line three'], blocksOf(block));
});

// 7. Nested block structure still yields one line per leaf item.
check('nested blocks produce one line per item', () => {
    const list = node('ol', { display: 'block' });
    for (let i = 1; i <= 3; i++) {
        const li = node('li', { display: 'list-item' });
        add(li, add(node('p', { display: 'block' }), txt(`第${i}项：值`)));
        add(list, li);
    }
    assertEqual(['第1项：值', '第2项：值', '第3项：值'], blocksOf(list));
});

// 8. Hidden and script content is not text.
check('hidden and script nodes are skipped', () => {
    const block = node('div', { display: 'block' });
    add(block, add(node('div', { display: 'none' }), txt('看不到')), add(node('script'), txt('var x = 1;')), add(node('div', { display: 'block' }), txt('看得见')));
    assertEqual(['看得见'], blocksOf(block));
});

// 9. The shape the read expression returns: rendered text wins, blocks are the
//    fallback for a message the page has scrolled out of view.
check('messageOf prefers rendered text and falls back to blocks', () => {
    const rendered = node('div', { display: 'block', innerText: 'rendered answer' });
    assertEqual({ text: 'rendered answer' }, messageOf(rendered));
    const scrolledAway = node('div', { display: 'block', innerText: '' });
    add(scrolledAway, add(node('div', { display: 'block' }), txt('第1项：甲')), add(node('div', { display: 'block' }), txt('第2项：乙')));
    assertEqual({ blocks: ['第1项：甲', '第2项：乙'] }, messageOf(scrolledAway));
});

// 10. A list is reported with the DOM's own ordering semantics, never with a
//     guessed index.
check('an ordered list keeps its semantics and its start', () => {
    const list = node('ol');
    add(list, add(node('li'), txt('第一')), add(node('li'), txt('第二')), add(node('li'), txt('第三')));
    const block = listBlockOf(list);
    assertEqual(true, block.ordered, 'ordered');
    assertEqual(1, block.start, 'start defaults to 1');
    assertEqual(3, block.items.length, 'item count');
    assertEqual([null, null, null], block.values, 'no per-item values in the markup');
    assertEqual(false, block.numbered, 'the item text carries no index of its own');

    const shifted = node('ol', {}, { start: '4' });
    add(shifted, add(node('li'), txt('丁')), add(node('li'), txt('戊')));
    assertEqual(4, listBlockOf(shifted).start, 'the start attribute is read');

    const valued = node('ol');
    add(valued, add(node('li', {}, { value: '7' }), txt('庚')), add(node('li'), txt('辛')));
    assertEqual([7, null], listBlockOf(valued).values, 'li value is read where the markup gives it');

    const unordered = node('ul');
    add(unordered, add(node('li'), txt('甲')));
    assertEqual(false, listBlockOf(unordered).ordered, 'a ul is not ordered');

    const already = node('ol');
    add(already, add(node('li'), txt('1. 甲')), add(node('li'), txt('2. 乙')));
    assertEqual(true, listBlockOf(already).numbered, 'items that number themselves say so');
});

// 11. A card is reported in reading order: its title, each list, and the heading
//     between them; a wrapper that only holds lists does not become a block.
check('a card reports headings and lists in reading order', () => {
    const card = node('div');
    const title = node('p');
    add(title, txt('摘要'));
    const wrapper = node('div');
    const first = node('ol');
    add(first, add(node('li'), txt('甲')), add(node('li'), txt('乙')));
    const heading = node('h2');
    add(heading, txt('完成总结'));
    const second = node('ol');
    add(second, add(node('li'), txt('丙')), add(node('li'), txt('丁')));
    add(wrapper, first, heading, second);
    add(card, title, wrapper);

    const blocks = summaryBlocksOf(card);
    assertEqual(4, blocks.length, 'title, list, heading, list');
    assertEqual('text', blocks[0].kind);
    assertEqual('摘要', blocks[0].text, 'the title is text, not a list');
    assertEqual('list', blocks[1].kind);
    assertEqual(2, blocks[1].items.length);
    assertEqual('text', blocks[2].kind);
    assertEqual(true, blocks[2].heading, 'an h2 is marked as a heading');
    assertEqual('list', blocks[3].kind);
    assertEqual(2, blocks[3].items.length);
});

console.log('');
console.log(`${passed} passed, ${failures.length} failed`);
if (failures.length) {
    for (const failure of failures) { console.log('  ' + failure); }
    process.exit(1);
}
