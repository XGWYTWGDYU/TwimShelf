# The web app

This is what you see when you open the TwimShelf server in a browser. The Linux desktop app shows
the same pages in a window of its own.

It is written in TypeScript with React. The library itself (posts, search, downloads, tagging) is
handled by the server; the pages only show it and send it what the user does.

## Run it while working on it

You need Rust, and Node in the version named in `web/.node-version`. Run everything from the root
of the repository.

1. Install what the pages need (once):

   ```bash
   npm ci --prefix web
   ```

2. Build the pages and the server:

   ```bash
   npm run build --prefix web && cargo build -p tl-server
   ```

3. Start the server on a test folder, not on your real library:

   ```bash
   TL_DATA=/tmp/tl-web-test TL_WEB=web/app/dist TL_PASSWORD=dev TL_PORT=8080 build/cache/cargo-target/debug/twimshelf-server
   ```

4. In a second terminal, start the pages:

   ```bash
   npm run dev --prefix web
   ```

Open http://localhost:5173 and sign in with `dev`. Changes to the pages show up as you save.
[docs/testdata.md](../docs/testdata.md) explains how to get some posts to look at.

If your server runs somewhere else, put its address in `TL_SERVER` before step 4.

Before committing, check the types and run the tests:

```bash
npm run check --prefix web
```

To see the pages in the desktop window on a Mac, build the test app with
`scripts/build.sh electron-macos`.

## Where to find things

| To change | Look in |
| --- | --- |
| The page with the posts, and search | `app/src/pages/browse` |
| The grid of pictures and videos | `app/src/pages/grid` |
| The picture viewer and video player | `app/src/viewer` |
| Settings | `app/src/pages/settings` |
| Sidebar, toolbar, menus, buttons, messages | `app/src/components` |
| Colours, text sizes, corners | `app/src/theme.css` |
| Texts | `packages/core/src/strings` |
| How the pages talk to the server | `packages/core/src` |
| The Linux desktop window | `electron` |

## Common changes

**Add a text.** Put it in a JSON file in all four languages (the format is at the top of
`scripts/catalog.py`), add it with the command below, and show it with `L('the.key')`.

```bash
python3 scripts/catalog.py add FILE.json --to web
```

**Ask the server for something.** Every function of the core can be called by its name:

```ts
import { core } from '../lib/core';

const stats = await core.read<LibraryStats>(core.b.tl_stats());
```

If it fails, `core.read` throws an error; show it with `L(error.message)`. What each function takes
and returns is described in `core/include/tl_core.h`.

**Change the library.** Call `libraryChanged()` afterwards, so that open lists and counts reload.

**Use a new function of the core.** Run the command below. It rewrites
`packages/core/src/generated/bindings.ts` and `server/src/dispatch.rs`, so don't edit those two by
hand. The types in `packages/core/src/models.ts` are not generated: update them yourself.

```bash
python3 scripts/bindings/web.py
```

**Open a menu or play a video.** Use `openMenu` and `viewer/Player.tsx`, not the browser's own
menus and video controls, which look out of place in the desktop window.

`packages/core` works without a page: keep React and anything from the browser window out of it.
