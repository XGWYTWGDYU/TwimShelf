// What becomes of a pairing, apart from the app so that it can be tested alone.

export interface Joined { running: boolean; account_key?: string | null; error?: string | null }

/** The core keeps the result of a pairing for as long as it runs. It is news only until its key is
 *  saved: then this answers false, however often it is asked. */
export async function takeJoined(join: Joined, saved: () => Promise<string | null>, adopt: (key: string) => Promise<unknown>): Promise<boolean> {
  const key = join.account_key;
  if (join.running || !key || await saved() === key) return false;
  await adopt(key);
  return true;
}
