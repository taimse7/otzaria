'use strict';

const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const dir = path.join(__dirname, 'external_book_demo');
const source = readFileSync(path.join(dir, 'index.js'), 'utf8');
const manifest = JSON.parse(readFileSync(path.join(dir, 'manifest.json'), 'utf8'));
const html = readFileSync(path.join(dir, manifest.entrypoint), 'utf8');
const item = manifest.contributes.startup.contextMenuItems[0];

function createPage() {
  const elements = Object.fromEntries(
    ['title', 'status', 'identity', 'sample'].map(id => {
      assert.match(html, new RegExp('id="' + id + '"'));
      return [id, { textContent: '', hidden: true }];
    })
  );
  const events = new Map();
  vm.runInNewContext(source, {
    Otzaria: { on(topic, callback) { events.set(topic, callback); } },
    document: { getElementById(id) { return elements[id]; } }
  }, { filename: 'external-book-demo/index.js', timeout: 1000 });
  assert.equal(events.size, 1);
  const handle = events.get('contextMenu.itemClicked');
  assert.equal(typeof handle, 'function');
  return { elements, handle };
}

function event(id, changes = {}) {
  return {
    itemId: item.id,
    selection: {
      type: 'external',
      source: 'external',
      bookTitle: 'Book ' + id,
      bookId: 'Book ' + id,
      bookUid: 'ext:oh:' + id,
      external: { provider: 'otzar', id }
    },
    ...changes
  };
}

// Fast fixture checks mirror the host's basic manifest rules. The Dart
// packager/installer tests remain the authoritative validation.
test('demo manifest satisfies host naming and packaging constraints', () => {
  assert.equal(manifest.schemaVersion, 1);
  assert.match(manifest.id, /^[a-z0-9_.-]+$/);
  assert.doesNotMatch(manifest.id, /^\.+$/);
  assert.ok(manifest.name.trim().length > 0 && manifest.name.trim().length <= 14);
  assert.equal(manifest.contributes.toolTab.title.trim(), manifest.name.trim());
  assert.ok(manifest.description.trim().length <= 150);
  assert.match(manifest.version, /^\d+\.\d+\.\d+(?:\+.*)?$/);
  assert.ok(['stable', 'beta', 'experimental'].includes(manifest.stability ?? 'stable'));
  assert.equal(manifest.entrypoint, 'index.html');
  assert.deepEqual(manifest.permissions, ['app.startup_contributions', 'reader.context_menu']);
});

test('demo manifest and entrypoint use the same external action contract', () => {
  assert.equal(manifest.minAppVersion, '0.9.99');
  assert.deepEqual(item.contexts, ['external-book']);
  assert.deepEqual(item.externalProviders, ['otzar']);
  assert.equal(item.openPlugin, true);
  assert.equal(item.newTab, true);
  assert.equal(manifest.contributes.toolTab.allowMultipleInstances, true);
  assert.match(html, /<script src="index\.js" defer><\/script>/);
  const page = createPage();
  page.handle(event(101));
  assert.equal(page.elements.title.textContent, 'Book 101');
  assert.deepEqual(JSON.parse(page.elements.identity.textContent), {
    id: 101, provider: 'otzar', bookUid: 'ext:oh:101', bookId: 'Book 101'
  });
  assert.equal(page.elements.sample.hidden, false);
});

test('unrelated actions, providers and normal books are ignored', () => {
  const page = createPage();
  const valid = event(101);
  for (const ignored of [
    { ...valid, itemId: 'another-action' },
    { ...valid, selection: null },
    { ...valid, selection: { ...valid.selection, type: 'pdf' } },
    { ...valid, selection: { ...valid.selection, source: 'library' } },
    { ...valid, selection: { ...valid.selection, external: null } },
    { ...valid, selection: { ...valid.selection, external: { provider: 'hebrewbooks', id: 101 } } }
  ]) page.handle(ignored);
  assert.equal(page.elements.identity.textContent, '');
  assert.equal(page.elements.sample.hidden, true);
});

test('two page instances preserve their own selected book identities', () => {
  const first = createPage();
  const second = createPage();
  first.handle(event(101));
  second.handle(event(202));
  assert.equal(JSON.parse(first.elements.identity.textContent).id, 101);
  assert.equal(JSON.parse(second.elements.identity.textContent).id, 202);
  assert.equal(first.elements.title.textContent, 'Book 101');
  assert.equal(second.elements.title.textContent, 'Book 202');
});
