// One turn-scoped limit card, read from a page that refuses an answer instead of
// producing one.
//
// This file is a single JavaScript *expression*. The tracked module writes one
// destination's `observe.quota.classifier` at it and passes the result to
// `orca eval --expression`; the two quoted tokens below are replaced with that
// destination's own selectors before it is ever sent to a page.
//
// Why it is separate from the read expression, and why it is this narrow:
//
//   * Measured on a real page: after a confirmed unique send, the newest
//     assistant answer held, instead of an answer, an explicit limit card - a
//     `div` with `role="button"`, no `data-testid` and no class hint, whose own
//     text begins with `Error`, names a narrow third-party usage limit, and
//     states when it resets. The scheduled ticks kept reading "no answer" and so
//     kept waiting, and a human had to close the request by hand.
//   * The same page still shows older cards. A page-wide scan therefore reports
//     a limit that is not the one in force, so this file looks at exactly one
//     element: the newest answer container the destination names. An older card
//     in an older turn is never seen, because it is never read.
//   * A loose match for "limit" would fire on an ordinary answer that mentions
//     the word. So a card must satisfy every one of these at once: it must be a
//     button-ish element *inside* that one answer, its own text must start with
//     the page's error label, and it must carry the limit wording *and* the
//     word the page uses for exhaustion.
//   * The card's own text is never returned. Only its kind, and - when the page
//     states them - the model and the reset, both length-capped and stripped of
//     anything that looks like an address or a URL. A global banner is read only
//     to corroborate those fields, and only after a card matched inside our own
//     answer.
//   * A relative window ("Resets in 3 hours") is a countdown frozen into the text
//     at the moment the error appeared, so it is reported as `resetIn` with
//     `resetBasis = "relative"` and is never presented as the time left now. An
//     absolute stamp, when the page states one, wins: `resetAt` with
//     `resetBasis = "absolute"`. Only a reset label followed by a real clock time
//     counts, so an unrelated timestamp on the page is never mistaken for it.
//   * The model is taken from an accessible name when the page has one ("Select
//     model, current: ..."), because that is where a live page put its actual
//     model, and only then from a labelled field. Unknown is reported as empty,
//     never guessed.
//
// The module decides whether a card it receives belongs to the request's own
// anchored turn; this file only says where the card is and what it says.

(() => {
    'use strict';

    const ANSWER_SELECTOR = '__ANSWER_SELECTOR__';
    const BANNER_SELECTOR = '__BANNER_SELECTOR__';
    const MODEL_SELECTOR = '__MODEL_SELECTOR__';

    const MAX_CARD_CHARS = 400;
    const MAX_FIELD_CHARS = 48;

    const out = {
        present: false,
        kind: '',
        model: '',
        resetIn: '',
        resetAt: '',
        resetBasis: '',
        index: null,
        answers: 0,
        scope: 'newest_answer',
        reason: ''
    };

    const usable = value => typeof value === 'string' && value !== '' && value.indexOf('__') !== 0;

    const textOf = el => {
        try { return String(el.innerText || '').trim(); }
        catch (e) { return ''; }
    };

    // A captured field is a fact about the limit, never the conversation: one
    // line, no address, no link, capped.
    const clean = value => {
        let text = String(value === undefined || value === null ? '' : value).replace(/\s+/g, ' ').trim();
        if (text === '' || text.length > MAX_FIELD_CHARS) { return ''; }
        if (text.indexOf('@') >= 0 || /https?:/i.test(text) || /\bwww\./i.test(text)) { return ''; }
        return text;
    };

    if (!usable(ANSWER_SELECTOR)) {
        out.reason = 'no_answer_selector';
        return JSON.stringify(out);
    }

    let answers = [];
    try { answers = Array.from(document.querySelectorAll(ANSWER_SELECTOR)); }
    catch (e) {
        out.reason = 'unusable_answer_selector';
        return JSON.stringify(out);
    }
    out.answers = answers.length;
    if (answers.length === 0) {
        out.reason = 'no_answer_container';
        return JSON.stringify(out);
    }

    // Exactly one element: the newest answer. Nothing else on the page is read.
    const answerEl = answers[answers.length - 1];
    out.index = answers.length - 1;
    if (!answerEl || typeof answerEl.querySelectorAll !== 'function') {
        out.reason = 'unreadable_answer_container';
        return JSON.stringify(out);
    }

    // The page's own label for a failed turn, its own exhaustion wording, and
    // the phrase that names the limit. All three, inside one button-ish card.
    const startsWithErrorLabel = text => /^\s*error\b/i.test(text);
    const namesThirdPartyLimit = text => /third[-\s]?party/i.test(text) && /limit|quota/i.test(text) && /reached|exhausted|used\s+up/i.test(text);

    const cardOf = element => {
        let candidates = [];
        try { candidates = Array.from(element.querySelectorAll('[role="button"], [role="alert"], [role="alertdialog"]')); }
        catch (e) { candidates = []; }
        for (const candidate of candidates) {
            const text = textOf(candidate);
            if (text === '' || text.length > MAX_CARD_CHARS) { continue; }
            if (!startsWithErrorLabel(text)) { continue; }
            if (!namesThirdPartyLimit(text)) { continue; }
            return { text: text };
        }
        return null;
    };

    const card = cardOf(answerEl);
    if (!card) {
        out.reason = 'no_card_in_newest_answer';
        return JSON.stringify(out);
    }

    out.present = true;
    out.kind = 'third_party_usage_limit';

    const labelled = (text, label) => {
        const match = text.match(new RegExp(label + '\\s*[:=\\-]\\s*([^\\n.;|]{1,' + MAX_FIELD_CHARS + '})', 'i'));
        return match ? clean(match[1]) : '';
    };

    // A relative window ("Resets in 3 hours") is a countdown frozen into the text
    // when the error appeared. It is reported, and it is never presented as the
    // current time left: only an absolute stamp is.
    const relativeResetOf = text => {
        const match = text.match(/resets?\s+in\s+([^\n.;|]{1,40})/i) || text.match(/reset\s+in\s*[:=\-]?\s*([^\n.;|]{1,40})/i);
        return match ? clean(match[1]) : '';
    };

    // An absolute reset, which requires a clock time and, where the page gives
    // one, a date. Anything vaguer is not a timestamp and is not reported as one.
    // A live page worded its absolute reset as "It will refresh on 2026/12/11
    // 22:30:00", so the label set covers refresh/refresh-on as well as reset, and
    // a seconds field is kept when the page states one.
    const RESET_LABEL = 'resets?|resetting|reset\\s+time|refresh(?:es|ed)?|重置|恢复|刷新';
    const absoluteResetOf = text => {
        const patterns = [
            new RegExp('(?:' + RESET_LABEL + ')\\D{0,20}?((?:\\d{4}[-/.])?\\d{1,2}[-/.]\\d{1,2}\\D{0,12}\\d{1,2}[:：]\\d{2}(?:[:：]\\d{2})?(?:\\s*[AaPp][Mm])?)', 'i'),
            new RegExp('(?:' + RESET_LABEL + ')\\D{0,16}?(\\d{1,2}[:：]\\d{2}(?:[:：]\\d{2})?(?:\\s*[AaPp][Mm])?)', 'i')
        ];
        for (const pattern of patterns) {
            const match = text.match(pattern);
            if (match) { const value = clean(match[1]); if (value !== '') { return value; } }
        }
        return '';
    };

    // The model the page is actually using is often only in an accessible name
    // ("Select model, current: ..."), not in the card's own text. The name is
    // preferred over a guessed label, and a name that carries an address or a URL
    // is dropped by `clean` like any other field.
    const modelFromAriaLabel = scope => {
        if (!scope) { return ''; }
        const candidates = [];
        try {
            const own = typeof scope.getAttribute === 'function' ? scope.getAttribute('aria-label') : '';
            if (own) { candidates.push(own); }
            if (typeof scope.querySelectorAll === 'function') {
                for (const node of Array.from(scope.querySelectorAll('[aria-label]'))) {
                    const label = node.getAttribute('aria-label');
                    if (label) { candidates.push(String(label)); }
                }
            }
        }
        catch (e) { return ''; }
        for (const label of candidates) {
            if (!/model|模型/i.test(label)) { continue; }
            const match = label.match(/[:：]\s*([^,;|]{1,48})$/);
            if (!match) { continue; }
            const value = clean(match[1].replace(/\s*[)\]]\s*$/, ''));
            if (value !== '') { return value; }
        }
        return '';
    };

    // The page's own model control may sit outside both the answer and the
    // banner; a live page put it there, with an accessible name beginning
    // "Select model, current: ...". Only a *single* such element is trusted, so
    // that an older or duplicated control cannot supply a stale model.
    const modelFromPage = () => {
        const scoped = usable(MODEL_SELECTOR) ? document.querySelectorAll(MODEL_SELECTOR) : null;
        if (scoped) {
            const value = modelFromAriaLabel(scoped.length > 0 ? scoped[scoped.length - 1] : null);
            if (value !== '') { return value; }
        }
        let candidates = [];
        try { candidates = Array.from(document.querySelectorAll('[aria-label]')); }
        catch (e) { return ''; }
        const matches = candidates.filter(node => /model|模型/i.test(String(node.getAttribute('aria-label') || '')) && /current|当前/i.test(String(node.getAttribute('aria-label') || '')));
        if (matches.length !== 1) { return ''; }
        return modelFromAriaLabel(matches[0]);
    };

    out.model = modelFromAriaLabel(answerEl) || labelled(card.text, 'model');
    out.resetIn = relativeResetOf(card.text);
    out.resetAt = absoluteResetOf(card.text);

    // A page-level banner may corroborate these facts, and nothing else: it is
    // consulted only once a card matched inside our own answer, it may only fill
    // what the card left out, and its absolute reset is preferred over the card's
    // frozen relative one.
    if (usable(BANNER_SELECTOR)) {
        let bannerText = '';
        let bannerEl = null;
        try {
            const banners = Array.from(document.querySelectorAll(BANNER_SELECTOR));
            bannerEl = banners.length > 0 ? banners[banners.length - 1] : null;
            bannerText = bannerEl ? textOf(bannerEl) : '';
        }
        catch (e) { bannerText = ''; bannerEl = null; }
        if (bannerText !== '' && bannerText.length <= MAX_CARD_CHARS) {
            if (out.resetAt === '') { out.resetAt = absoluteResetOf(bannerText); }
            if (out.resetIn === '') { out.resetIn = relativeResetOf(bannerText); }
        }
        if (out.model === '') { out.model = modelFromAriaLabel(bannerEl) || labelled(bannerText, 'model'); }
    }
    if (out.model === '') { out.model = modelFromPage(); }

    out.resetBasis = out.resetAt !== '' ? 'absolute' : (out.resetIn !== '' ? 'relative' : '');

    return JSON.stringify(out);
})()
