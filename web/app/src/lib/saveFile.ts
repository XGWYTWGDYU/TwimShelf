import { core } from './core';

type SaveResult = { status: 'saved'; savedName: string } | { status: 'cancelled' | 'download' | 'kept' };

/** `keepEarlier`: a file already at the place chosen stays ('kept'), for a backup that left something out. */
export async function saveFile(path: string, name: string, keepEarlier = false): Promise<SaveResult> {
  const url = core.fileUrl(path);
  if (window.twimshelf?.saveFile) {
    try {
      const savedName = await window.twimshelf.saveFile(url, name, keepEarlier);
      if (savedName && typeof savedName !== 'string') return { status: 'kept' };
      return savedName ? { status: 'saved', savedName } : { status: 'cancelled' };
    } catch {
      throw new Error('common.notDone');
    }
  }
  const link = document.createElement('a');
  link.href = url;
  link.download = name;
  link.click();
  return { status: 'download' };
}
