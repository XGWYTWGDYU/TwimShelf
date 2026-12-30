import assert from 'node:assert/strict';
import { test } from 'node:test';
import { barWidth, canTurnPages, controlsStay, escapeCloses, exactTime, markAt, postRange, stripKind, tagsWidth, textPlace, timeLeft } from '../src/viewer/rules.ts';
import { suggestTags } from '../src/lib/tagSuggestions.ts';

test('no page is turned while the tags are open, and Esc closes them first', () => {
  assert.equal(canTurnPages(true), false);
  assert.equal(canTurnPages(false), true);
  assert.equal(escapeCloses(true), 'tags');
  assert.equal(escapeCloses(false), 'viewer');
});

test('one media shows nothing, up to seven photos squares, more or any video dots', () => {
  const photos = (n: number) => new Array(n).fill(false);
  assert.equal(stripKind(photos(1)), 'none');
  assert.equal(stripKind([true]), 'none');
  assert.equal(stripKind(photos(2)), 'squares');
  assert.equal(stripKind(photos(7)), 'squares');
  assert.equal(stripKind(photos(8)), 'dots');
  assert.equal(stripKind([false, true]), 'dots');
});

test('sliding along the marks reaches each media, and stops at the ends', () => {
  assert.deepEqual([-20, 0, 45, 46, 200, 900].map((x) => markAt(x, 184, 4)), [0, 0, 0, 1, 3, 3]);
  assert.equal(markAt(10, 0, 4), 0);
});

test('a post is the media beside this one with the same post', () => {
  const items = ['a', 'b', 'b', 'b', 'c', 'b'].map((post_id) => ({ post_id }));
  assert.deepEqual(postRange(items, 2), [1, 3]);
  assert.deepEqual(postRange(items, 0), [0, 0]);
  assert.deepEqual(postRange(items, 5), [5, 5]);
});

test('the controls go only over a video that plays and is left alone', () => {
  const playing = { videoPlaying: true, scrubbing: false, tagsOpen: false, textOpen: false };
  assert.equal(controlsStay(playing), false);
  assert.equal(controlsStay({ ...playing, videoPlaying: false }), true);
  assert.equal(controlsStay({ ...playing, scrubbing: true }), true);
  assert.equal(controlsStay({ ...playing, tagsOpen: true }), true);
  assert.equal(controlsStay({ ...playing, textOpen: true }), true);
});

test('the text and the bar never share a place', () => {
  for (let media = 200; media <= 2600; media += 20) {
    const bar = barWidth(media), text = textPlace(media, bar);
    if (!text.aboveBar) assert.ok(20 + text.width < (media - bar) / 2, `${media}`);
  }
  assert.equal(textPlace(600, null).aboveBar, false);
});

test('a narrow window gives the tags less, and leaves the media room', () => {
  assert.equal(tagsWidth(1400), 300);
  assert.equal(tagsWidth(560), 252);
  assert.equal(tagsWidth(400), 220);
});

test('the exact time and what is left', () => {
  assert.equal(exactTime(9.6), '00:09.60');
  assert.equal(exactTime(3725.05), '1:02:05.05');
  assert.equal(exactTime(NaN), '00:00.00');
  assert.equal(timeLeft(9.6, 15), '−00:05');
  assert.equal(timeLeft(20, 15), '−00:00');
});

test('tags are offered with the user\'s own first, without those there already', () => {
  const t = (label: string, user: number, ai: number) => ({ label, user, ai, count: user + ai });
  const all = [t('cat', 0, 9), t('car', 1, 0), t('dog', 3, 0), t('scarf', 2, 2)];
  assert.deepEqual(suggestTags(all, ' CA ', () => false).map((x) => x.label), ['scarf', 'car', 'cat']);
  assert.deepEqual(suggestTags(all, '', (l) => l === 'dog').map((x) => x.label), ['scarf', 'car', 'cat']);
});
