// One page read for a DeepSeek-style web chat, expressed as the generic page
// model the tracked trial understands.
//
// This file is a single JavaScript *expression*. A tracked destination points at
// it with `observe.adapter: "deepseek-dom"`, and the module passes its text to
// `orca eval --expression`. It returns a JSON string with `turns`, `answers`,
// `answerTurns` and one extra `diagnostics` object that only the read-only
// preflight prints.
//
// Why this file exists
// --------------------
// This page virtualises its conversation. Measured live, the rendered list was
//
//     [ assistant answer ] [ user question ] [ assistant answer ]
//
// because the user message that owned the first answer had already been dropped
// from the DOM. A read that walks the list and assigns "the turn counter so far,
// or zero if none yet" therefore hands that first answer to turn 0 - which was
// this request's own turn - and a single handback joined a *previous* reply into
// a later answer. The counted facts of that run: a 70-item request came back as
// 171 lines holding two lists, one of them the earlier 100-item answer.
//
// So identity is never guessed here. An assistant message is attributed to a
// user turn only when that turn is verifiably rendered before it, and it is
// dropped otherwise:
//
//   * an assistant message before any user message has no turn of its own - its
//     user node is gone - so it is not reported at all;
//   * this page renders exactly one assistant message per user turn (measured,
//     not assumed: two consecutive assistant messages with no user message
//     between them means the user node of the later one is missing), so only the
//     first of such a run is attributed and the rest are dropped.
//
// Dropping is the safe direction for this trial: an answer that is not reported
// can never be joined, and a dropped bubble that carried the completion marker
// means the request does not complete rather than completing with someone
// else's words. Every drop is counted in `diagnostics` so the preflight can show
// it instead of hiding it.
//
// Two other things this file deliberately does not do: it reports no `complete`
// and no `streaming` signal, because this page was measured to expose neither
// (completion therefore falls back to `settleTicks` quiescence, exactly as
// before), and it reads the rendered DOM only - no provider websocket, no
// internal API, no cookie, no token, no page storage.

(() => {
    'use strict';

    // ------------------------------------------------------------- tiers ----
    // Tier 1 is the class this build actually renders; tier 2 is a class-hash
    // tolerant fallback, reported as `degraded` so DOM drift shows up in the
    // preflight instead of in a silent behaviour change.
    const TIERS = {
        container: [
            { id: 'deepseek.message.ds_message', tier: 1, css: '.ds-message' },
            { id: 'deepseek.message.class_hint', tier: 2, css: '[class*="ds-message"]' }
        ],
        answerBody: [
            { id: 'deepseek.answer.markdown', tier: 1, css: '.ds-markdown' },
            { id: 'deepseek.answer.markdown_hint', tier: 2, css: '[class*="markdown"]' }
        ]
    };

    const diagnostics = {
        tiers: {},
        degraded: [],
        containers: 0,
        userMessages: 0,
        assistantMessages: 0,
        answersDroppedBeforeFirstTurn: 0,
        answersDroppedUnpairedRun: 0,
        answersUnpaired: 0,
        emptyTurnsSkipped: 0
    };

    // The first tier that matches anything wins; a tier-2 win is degraded.
    const select = slot => {
        for (const candidate of TIERS[slot]) {
            const found = Array.from(document.querySelectorAll(candidate.css));
            if (found.length) {
                diagnostics.tiers[slot] = candidate.id;
                if (candidate.tier > 1) { diagnostics.degraded.push(candidate.id); }
                return found;
            }
        }
        diagnostics.tiers[slot] = null;
        diagnostics.degraded.push('missing:' + slot);
        return [];
    };

    // One message as plain text. `innerText` is what the page renders; a message
    // it has scrolled out of view still has its element but no rendered text, so
    // the content text is the fallback rather than a blank.
    const textOf = el => {
        if (!el) { return ''; }
        const rendered = (el.innerText || '').trim();
        return rendered || (el.textContent || '').trim();
    };

    const containers = select('container');
    const answerBodies = select('answerBody');
    diagnostics.containers = containers.length;

    // `querySelectorAll` answers in document order, so the list is already the
    // rendered chronology this file reads. No re-sorting, and no clock, no id and
    // no ordering by text: only where the renderer put each message.
    const ordered = containers;

    const userTurns = [];          // one entry per verified user turn
    const answers = [];            // assistant messages, verified only
    const answerTurns = [];        // which user turn each reported answer belongs to
    const seen = [];
    let turn = -1;
    let lastWasAnswer = false;

    for (const node of ordered) {
        // A nested message container is never counted twice: document order puts
        // the outer one first, so an already seen container that holds this node
        // means this node is not a message of its own.
        if (seen.some(outer => outer !== node && outer.contains(node))) { continue; }
        seen.push(node);

        const body = answerBodies.find(candidate => node === candidate || node.contains(candidate));
        if (body) {
            diagnostics.assistantMessages++;
            const text = textOf(body);
            if (turn < 0) {
                // No user message is rendered before this answer, so the turn it
                // belongs to is gone. Guessing "turn 0" here is exactly the bug
                // this file exists to close.
                diagnostics.answersDroppedBeforeFirstTurn++;
                diagnostics.answersUnpaired++;
            } else if (lastWasAnswer) {
                // Two assistant messages in a row: this page renders one per
                // user turn, so the later one lost its user node.
                diagnostics.answersDroppedUnpairedRun++;
                diagnostics.answersUnpaired++;
            } else {
                answers.push(text);
                answerTurns.push(turn);
                lastWasAnswer = true;
            }
            continue;
        }

        const text = textOf(node);
        if (!text) {
            // An empty user node still occupies a position in the chronology, so
            // it advances the turn counter; it just has nothing to compare.
            diagnostics.emptyTurnsSkipped++;
        }
        userTurns.push(text);
        turn++;
        diagnostics.userMessages++;
        lastWasAnswer = false;
    }

    return JSON.stringify({
        turns: userTurns,
        answers: answers,
        answerTurns: answerTurns,
        diagnostics: diagnostics
    });
})()

