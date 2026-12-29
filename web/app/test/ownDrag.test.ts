import assert from 'node:assert/strict';
import { test } from 'node:test';
import { dragEnded, draggedOut, fromElsewhere } from '../src/lib/ownDrag.ts';

const files = (...names: string[]) => names.map((name) => ({ name }));

test('media let go over the window they came from are not imported again', () => {
  draggedOut(['/data/library/blobs/ab/ab12.jpg', 'C:\\data\\cd34.mp4']);
  assert.deepEqual(fromElsewhere(files('ab12.jpg', 'cd34.mp4')), []);
});

test('files from elsewhere are imported right after a drag out, though nobody said it ended', () => {
  draggedOut(['/data/library/blobs/ab/ab12.jpg']);
  assert.deepEqual(fromElsewhere(files('holiday.jpg', 'ab12.jpg')), files('holiday.jpg'));
});

test('once the drag is over the same file can be imported', () => {
  draggedOut(['/data/library/blobs/ab/ab12.jpg']);
  dragEnded();
  assert.deepEqual(fromElsewhere(files('ab12.jpg')), files('ab12.jpg'));
});
