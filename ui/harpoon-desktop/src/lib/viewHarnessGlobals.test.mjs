// The view harness borrows globals from a jsdom window. These tests pin that it gives every one of them back.
import assert from "node:assert/strict";
import test from "node:test";
import { JSDOM } from "jsdom";

const NATIVE_AC = globalThis.AbortController;
const NATIVE_AS = globalThis.AbortSignal;
const snapshot = (keys) => Object.fromEntries(keys.map((k) => [k, Object.getOwnPropertyDescriptor(globalThis, k)]));
const NATIVE_EVENT = globalThis.Event; // Event itself stays jsdom's after shutdown, so keep Node's for the check below
const NATIVE = snapshot(["window", "document", "navigator", "HTMLElement", "Element", "SVGElement", "KeyboardEvent", "MouseEvent", "Event", "Node", "getComputedStyle",
  "HTMLButtonElement", "ShadowRoot", "DOMRect", "MutationObserver", "AbortController", "AbortSignal"]); // before the harness is loaded

const { ADDED_GLOBALS, DOM_GLOBALS, installDomGlobals, shutdown } = await import("./viewHarness.mjs"); // installs its own set on import
const newWin = () => new JSDOM("<!doctype html><body></body>", { url: "http://localhost/" }).window;

test("the harness provides every global Driver.js needs, from one window", () => {
  for (const k of ["HTMLButtonElement", "ShadowRoot", "DOMRect", "MutationObserver", "AbortController", "AbortSignal"]) assert.ok(DOM_GLOBALS.includes(k), k);
  assert.equal(globalThis.AbortController, window.AbortController);
  assert.notEqual(globalThis.AbortController, NATIVE_AC);
  assert.ok(new window.DOMRect() instanceof globalThis.DOMRect);
  assert.doesNotThrow(() => document.body.addEventListener("x", () => {}, { signal: new AbortController().signal }), "a jsdom signal is accepted by jsdom elements");
});

test("repeated install and restore leaves globalThis exactly as it was, with no leaks", () => {
  const before = snapshot(DOM_GLOBALS);
  const names = Object.getOwnPropertyNames(globalThis).sort();
  for (let i = 0; i < 3; i++) {
    const win = newWin();
    const restore = installDomGlobals(win);
    assert.equal(globalThis.MutationObserver, win.MutationObserver, "the new window's globals are live");
    assert.notEqual(globalThis.document, undefined);
    restore();
    assert.deepEqual(snapshot(DOM_GLOBALS), before, `round ${i}`);
    win.close();
  }
  assert.deepEqual(Object.getOwnPropertyNames(globalThis).sort(), names);
});

test("nested installs unwind in order", () => {
  const before = snapshot(DOM_GLOBALS);
  const a = newWin(); const b = newWin();
  const ra = installDomGlobals(a); const rb = installDomGlobals(b);
  assert.equal(globalThis.document, b.document);
  rb(); assert.equal(globalThis.document, a.document);
  ra(); assert.deepEqual(snapshot(DOM_GLOBALS), before);
  a.close(); b.close();
});

test("shutdown gives Node's own AbortController and AbortSignal back, and removes the other added ones", () => {
  shutdown();
  assert.equal(globalThis.AbortController, NATIVE_AC);
  assert.equal(globalThis.AbortSignal, NATIVE_AS);
  assert.deepEqual(snapshot(ADDED_GLOBALS), Object.fromEntries(ADDED_GLOBALS.map((k) => [k, NATIVE[k]])), "each added global is as it was before the harness loaded (Node's own, or absent)");
  assert.ok(globalThis.window && globalThis.document, "window and document stay: React work still in flight at the end of a file needs them");
  // Node's own pieces still work together afterwards.
  const ac = new AbortController();
  const et = new EventTarget();
  let hit = 0;
  et.addEventListener("x", () => hit++, { signal: ac.signal });
  et.dispatchEvent(new NATIVE_EVENT("x")); ac.abort(); et.dispatchEvent(new NATIVE_EVENT("x"));
  assert.equal(hit, 1);
  assert.equal(AbortSignal.abort().aborted, true);
});
