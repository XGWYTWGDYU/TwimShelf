// What this window dragged out itself, told by the names of the files: such a drop is not imported
// again. (Not by time: the system's own drag ends without telling the page, and files dropped from
// elsewhere soon after it are to be imported.)
let names = new Set<string>();

const nameOf = (path: string) => path.split(/[\\/]/).pop() ?? path;

export function draggedOut(paths: string[]): void { names = new Set(paths.map(nameOf)); }
/** The drag is over. */
export function dragEnded(): void { names.clear(); }
/** What is over the window may be what it dragged out: no invitation to drop it here. */
export const mayBeOwn = () => names.size > 0;
/** What of a drop came from elsewhere. */
export const fromElsewhere = <T extends { name: string }>(files: T[]): T[] => files.filter((f) => !names.has(f.name));
