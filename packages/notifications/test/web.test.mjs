import { afterEach, expect, test } from 'bun:test';
import { implementation } from '../web/index.js';

const original = Object.getOwnPropertyDescriptor(globalThis, 'Notification');
afterEach(() => {
  if (original) Object.defineProperty(globalThis, 'Notification', original);
  else delete globalThis.Notification;
});

test('an empty tag is no tag: a second post and a close leave the first up', async () => {
  const closed = [];
  globalThis.Notification = class {
    static permission = 'granted';
    constructor(title) { this.title = title; }
    addEventListener() {}
    close() { closed.push(this.title); }
  };
  const impl = implementation({ changed() {}, activation() {}, emit() {}, foreground: () => true });
  expect(await impl.showNotification({ title: 'first', tag: '' })).toBe(null);
  expect(await impl.showNotification({ title: 'second', tag: '' })).toBe(null);
  expect(await impl.closeNotification({ tag: '' })).toBe(null);
  expect(closed).toEqual([]);
  // A named tag still replaces and closes.
  await impl.showNotification({ title: 'third', tag: 'a' });
  await impl.showNotification({ title: 'fourth', tag: 'a' });
  await impl.closeNotification({ tag: 'a' });
  expect(closed).toEqual(['third', 'fourth']);
});

// pinkoo (C16): the lists hold the tagged posts waiting on this page's timers and those still shown.
test('pending and delivered list the tagged posts as posted, and a close or a dismissal takes them off', async () => {
  const shown = [];
  globalThis.Notification = class {
    static permission = 'granted';
    constructor(title) { this.title = title; shown.push(this); }
    addEventListener() {}
    close() { this.onclose?.(); }
  };
  const impl = implementation({ changed() {}, activation() {}, emit() {}, foreground: () => true });
  const at = Date.now() + 60_000;
  await impl.showNotification({ title: 'Hora', body: 'Pílula', tag: 'dose:1', data: '{"k":1}' });
  await impl.showNotification({ title: 'De novo', tag: 'dose:1:again', showTrigger: at });
  await impl.showNotification({ title: 'untagged' });
  expect(await impl.deliveredNotifications()).toEqual([{ tag: 'dose:1', data: '{"k":1}', title: 'Hora', body: 'Pílula', showTrigger: null }]);
  expect(await impl.pendingNotifications()).toEqual([{ tag: 'dose:1:again', data: null, title: 'De novo', body: null, showTrigger: at }]);
  await impl.closeNotification({ tag: 'dose:1:again' });
  expect(await impl.pendingNotifications()).toEqual([]);
  // The person closed it.
  shown[0].close();
  expect(await impl.deliveredNotifications()).toEqual([]);
});

// pinkoo (C17): many tags in one call, waiting and shown alike; an empty tag is still no tag.
test('closeNotifications closes each tag it names and leaves the rest', async () => {
  const closed = [];
  globalThis.Notification = class {
    static permission = 'granted';
    constructor(title) { this.title = title; }
    addEventListener() {}
    close() { closed.push(this.title); this.onclose?.(); }
  };
  const impl = implementation({ changed() {}, activation() {}, emit() {}, foreground: () => true });
  await impl.showNotification({ title: 'a', tag: 'dose:1' });
  await impl.showNotification({ title: 'b', tag: 'dose:2' });
  await impl.showNotification({ title: 'c', tag: 'dose:3', showTrigger: Date.now() + 60_000 });
  await impl.showNotification({ title: 'untagged', tag: '' });
  expect(await impl.closeNotifications({ tags: ['dose:1', 'dose:3', '', 'gone'] })).toBe(null);
  expect(closed).toEqual(['a']);
  expect((await impl.deliveredNotifications()).map(n => n.tag)).toEqual(['dose:2']);
  expect(await impl.pendingNotifications()).toEqual([]);
});
