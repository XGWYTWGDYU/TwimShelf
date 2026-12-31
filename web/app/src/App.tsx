// The window: the sidebar and the page beside it (each page has its toolbar on top); when the
// media viewer is open, it fills only the content pane beside the sidebar.
import { Suspense, useEffect, useRef, useState } from 'react';
import { Sidebar } from './components/Sidebar';
import { Toasts } from './components/toast';
import { MenuHost } from './components/Menu';
import { DropImport } from './components/DropImport';
import { PetLayer } from './components/PetLayer';
import { ActivityPanel } from './components/ActivityPanel';
import { WelcomeHost } from './components/WelcomeModal';
import { background, go, useRoute, type GridPlace, type Route } from './lib/router';
import { installAppMenu } from './lib/commands';
import { followJoin } from './lib/account';
import { watchClocks } from './lib/clock';
import { core, desktop } from './lib/core';
import { useStore } from './lib/hooks';
import { folders, libraryVersion } from './lib/library';
import { keepLibraryWarm } from './lib/thumbs';
import { watchVideoPosters } from './lib/offload';
import { checkExtensionUpdate, checkForUpdate, requestExtensionAutoCheck, tidyUpdates } from './lib/update';
import { enableAutoTagging } from './pages/settings/aiTagging';
import { closeViewerImmediately, ViewerHost } from './viewer/Viewer';
import BrowsePage from './pages/browse/BrowsePage';
import './App.css';

import GridPage from './pages/grid/GridPage';
import FoldersPage from './pages/FoldersPage';
import TagsPage from './pages/TagsPage';
import SettingsPanel from './pages/settings/SettingsPanel';

type PageSlot =
  | { key: string; kind: 'grid'; place: GridPlace; folder?: string }
  | { key: 'folders'; kind: 'folders' }
  | { key: 'tags'; kind: 'tags' };

function slotOf(r: Route): PageSlot | null {
  switch (r.page) {
    case 'browse': return null;
    case 'grid': return { key: `grid:${r.place}:${r.folder ?? ''}`, kind: 'grid', place: r.place, folder: r.folder };
    case 'folders': return { key: 'folders', kind: 'folders' };
    case 'tags': return { key: 'tags', kind: 'tags' };
    case 'settings': return null;
  }
}

export default function App() {
  const route = useRoute();
  // the settings float over the window (as Claude's): the window keeps showing the place under them
  const r = useStore(background);
  const folderList = useStore(folders);
  useEffect(installAppMenu, []);
  useEffect(() => {
    enableAutoTagging();
    void core.read(core.b.tl_trash_expire()).catch(() => {});
    // (one after the other: the extension's question waits until the app's is answered)
    const t = window.setTimeout(async () => {
      if (desktop) await tidyUpdates();
      await checkForUpdate(false);
      if (desktop) await checkExtensionUpdate(false);
    }, 4000);
    const poll = desktop
      ? window.setInterval(() => {
        void core.b.tl_ext_take_open_settings().then((open) => {
          if (!open) return;
          window.twimshelf?.focusWindow?.();
          requestExtensionAutoCheck();
          go({ page: 'settings', sub: 'extension' });
        }).catch(() => {});
      }, 1200)
      : 0;
    // videos get the posters that let them be offloaded (while this device optimizes storage)
    const stopPosters = watchVideoPosters();
    void followJoin();
    const stopClocks = watchClocks();
    const stopWarm = keepLibraryWarm((fn) => libraryVersion.subscribe(fn));
    return () => {
      stopPosters();
      stopWarm();
      stopClocks();
      window.clearTimeout(t);
      if (poll) window.clearInterval(poll);
    };
  }, []);
  // 浏览 keeps its search while another page is shown; every other visited page stays mounted too
  const lastBrowse = useRef<Extract<Route, { page: 'browse' }>>({ page: 'browse' });
  if (r.page === 'browse') lastBrowse.current = r;
  const currentSlot = slotOf(r);
  const [mounted, setMounted] = useState<PageSlot[]>(() => (currentSlot ? [currentSlot] : []));
  useEffect(() => {
    if (!currentSlot) return;
    setMounted((prev) => (prev.some((s) => s.key === currentSlot.key) ? prev : [...prev, currentSlot]));
  }, [currentSlot?.key]);
  // evict cached folder pages once their folder is deleted
  useEffect(() => {
    if (!folderList) return;
    const live = new Set(folderList.folders.map((f) => f.name));
    setMounted((prev) => {
      const next = prev.filter((s) => !(s.kind === 'grid' && s.place === 'folder' && s.folder && !live.has(s.folder)));
      return next.length === prev.length ? prev : next;
    });
  }, [folderList]);
  const prevRoute = useRef(r);
  useEffect(() => {
    if (prevRoute.current !== r) {
      prevRoute.current = r;
      closeViewerImmediately();
    }
  }, [r]);
  return (
    <div className="app">
      <Sidebar />
      <main className="main">
        {/* Every visited page stays mounted (hidden when inactive) for instant sidebar switching */}
        <div className="main-page" hidden={r.page !== 'browse'}><BrowsePage route={lastBrowse.current} active={r.page === 'browse'} /></div>
        {mounted.map((slot) => {
          const active = currentSlot?.key === slot.key;
          return (
            <div key={slot.key} className="main-page" hidden={!active}>
              <Suspense fallback={null}>
                {slot.kind === 'grid' && <GridPage place={slot.place} folder={slot.folder} active={active} />}
                {slot.kind === 'folders' && <FoldersPage />}
                {slot.kind === 'tags' && <TagsPage />}
              </Suspense>
            </div>
          );
        })}
        <ActivityPanel />
      </main>
      {/* the viewer covers the whole window, the sidebar too (as the Mac) */}
      <ViewerHost />
      {route.page === 'settings' && <SettingsPanel sub={route.sub} />}
      <PetLayer />
      <Toasts />
      <MenuHost />
      <DropImport />
      <WelcomeHost />
    </div>
  );
}
