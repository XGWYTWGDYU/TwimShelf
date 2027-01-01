// The app's one Core: the page's own server (the web), or the local one the Electron app gives.
import { Core, httpTransport, setKeywords, setStrings, pickLanguage, type Strings } from '@twimshelf/core';
import en from '@twimshelf/core/src/strings/en.json';

/** An item of a system menu (Electron): what the page sends to the desktop app. */
export type NativeMenuItem = 'separator' | { id?: string; label: string; enabled?: boolean; checked?: boolean; accel?: string; role?: string; children?: NativeMenuItem[] };

declare global {
  interface Window {
    /** Set by the Electron app's preload. Its window is served by its own local server (signed
     *  in by a cookie the app sets), so the page talks to it exactly like the web page does. */
    twimshelf?: {
      desktop: true;
      platform: string;
      arch?: string;
      appVersion?: string;
      updateRepo?: string;
      popupMenu?: (items: NativeMenuItem[], x: number, y: number) => Promise<string | null>;
      setAppMenu?: (menus: { label: string; role?: string; items: (NativeMenuItem | 'separator')[] }[]) => void;
      onAppMenu?: (f: (id: string) => void) => () => void;
      setViewerMode?: (on: boolean, overMedia: boolean) => void;
      toggleFullScreen?: () => void;
      saveFile?: (url: string, name: string, keepEarlier?: boolean) => Promise<string | { kept: true } | null>;
      showItemInFolder?: (path: string) => void;
      /** The system's own drag of these files, `picture` (a data URL) beside the pointer. */
      dragFiles?: (paths: string[], picture: string) => void;
      openPath?: (path: string) => Promise<boolean>;
      focusWindow?: () => void;
      /** The desktop app's icon (a data URL), or ''. */
      appIcon?: string;
      getMascotEnabled?: () => Promise<boolean>;
      setMascotEnabled?: (enabled: boolean) => Promise<void>;
      getLoginItem?: () => Promise<boolean>;
      setLoginItem?: (enabled: boolean) => Promise<boolean>;
      getKeepRunning?: () => Promise<boolean>;
      setKeepRunning?: (on: boolean) => Promise<boolean>;
      getUpdatePrefs?: () => Promise<{ lastCheck?: number; skipped?: string; extLastCheck?: number; extSkipped?: string }>;
      setUpdatePrefs?: (prefs: { lastCheck?: number; skipped?: string; extLastCheck?: number; extSkipped?: string }) => Promise<void>;
      installUpdate?: (serverFile: string) => Promise<{ replaced: boolean; path: string }>;
      relaunch?: () => Promise<void>;
    };
  }
}

/** The desktop (Electron) app rather than a browser. */
export const desktop = window.twimshelf?.desktop === true;

export const core = new Core(
  httpTransport({
    onSignedOut: () => {
      if (!desktop) location.href = `/login?next=${encodeURIComponent(location.pathname + location.hash)}`;
    },
  }),
);

const languages: Record<string, () => Promise<{ default: Strings }>> = {
  'zh-Hans': () => import('@twimshelf/core/src/strings/zh-Hans.json'),
  'zh-Hant': () => import('@twimshelf/core/src/strings/zh-Hant.json'),
  ja: () => import('@twimshelf/core/src/strings/ja.json'),
};

export let language = 'en';

/** Loads the UI strings for the browser's language and tells the core. */
export async function loadLanguage(): Promise<void> {
  language = pickLanguage(['en', ...Object.keys(languages)], navigator.languages);
  const table = language === 'en' ? en : (await languages[language]()).default;
  setStrings(language, table as Strings, en as Strings);
  document.documentElement.lang = language;
  await core.b.tl_set_language(language);
  setKeywords(await core.search({ ask: 'conditions' }));
}
