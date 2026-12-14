// The settings as Claude shows its own: a view floating over the window, its title and a close
// button on top, the places on the left (with a search over their names) and the chosen place on
// the right as a plain list of rows. A place a level down (the model store, import records)
// opens in the same pane with a Back button. Esc, the close button or a click beside it closes it.
import { useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { L } from '@twimshelf/core';
import { Download, Eye, HardDrive, Info, Package, Puzzle, RefreshCw, Search, SlidersHorizontal, Sparkles, Tags, X } from 'lucide-react';
import { PanelContext } from '../../components/panel';
import { closeSettings } from '../../lib/router';
import SettingsPage from './SettingsPage';
import { settings } from './settingsControls';
import './SettingsPanel.css';

type Place = { sub?: string; label: string; icon: ReactNode };

const z = 17, sw = 1.8;

/** The places, in groups (a line between groups), as Claude's list. */
function groups(): Place[][] {
  return [
    [{ label: L('settings.general'), icon: <SlidersHorizontal size={z} strokeWidth={sw} /> }],
    [
      { sub: 'downloads', label: L('common.downloadPosts'), icon: <Download size={z} strokeWidth={sw} /> },
      { sub: 'import-backup', label: L('common.importAndBackup'), icon: <Package size={z} strokeWidth={sw} /> },
      { sub: 'tags', label: L('common.tags'), icon: <Tags size={z} strokeWidth={sw} /> },
    ],
    [
      { sub: 'ai', label: L('common.aiModels'), icon: <Sparkles size={z} strokeWidth={sw} /> },
      { sub: 'sync', label: L('mac.sync'), icon: <RefreshCw size={z} strokeWidth={sw} /> },
      { sub: 'extension', label: L('ext.title'), icon: <Puzzle size={z} strokeWidth={sw} /> },
    ],
    [
      { sub: 'display', label: L('settings.display'), icon: <Eye size={z} strokeWidth={sw} /> },
      { sub: 'storage', label: L('storage.title'), icon: <HardDrive size={z} strokeWidth={sw} /> },
    ],
    [{ sub: 'about', label: L('settings.about'), icon: <Info size={z} strokeWidth={sw} /> }],
  ];
}

/** The place a page a level down belongs to (it stays selected in the list). */
const parentOf: Record<string, string | undefined> = {
  'model-hub': 'ai',
  'optimize-storage': 'sync',
  'import-records': 'import-backup',
  problems: 'about',
  'clear-all-data': undefined,
};

export default function SettingsPanel({ sub }: { sub?: string }) {
  const [query, setQuery] = useState('');
  const box = useRef<HTMLDivElement>(null);
  const all = useMemo(groups, []);
  const nested = !!sub && Object.hasOwn(parentOf, sub);
  const selected = nested ? parentOf[sub!] : sub;

  useEffect(() => {
    const key = (e: KeyboardEvent) => {
      // a dialog or a menu over the panel takes Esc first
      if (e.key !== 'Escape' || e.defaultPrevented || document.querySelector('.dialog-scrim, .menu-scrim, .welcome-scrim')) return;
      e.preventDefault();
      closeSettings();
    };
    window.addEventListener('keydown', key);
    box.current?.focus();
    return () => window.removeEventListener('keydown', key);
  }, []);

  const q = query.trim().toLowerCase();
  const shown = all.map((g) => g.filter((p) => !q || p.label.toLowerCase().includes(q))).filter((g) => g.length > 0);

  return (
    <div className="sp-scrim" onMouseDown={(e) => { if (e.target === e.currentTarget) closeSettings(); }}>
      <div className="sp" ref={box} tabIndex={-1} role="dialog" aria-modal="true" aria-labelledby="sp-title">
        <header className="sp-head">
          <h1 className="sp-title" id="sp-title">{L('place.settings')}</h1>
          <button type="button" className="sp-close" aria-label={L('common.close')} data-testid="settings-close" onClick={closeSettings}>
            <X size={18} strokeWidth={1.8} />
          </button>
        </header>
        <div className="sp-body">
          <nav className="sp-nav" aria-label={L('place.settings')}>
            <label className="sp-search">
              <Search size={15} strokeWidth={1.8} />
              <input value={query} placeholder={L('common.search')} onChange={(e) => setQuery(e.target.value)}
                onKeyDown={(e) => { if (e.key === 'Enter' && shown[0]?.[0]) settings(shown[0][0].sub); }} />
            </label>
            {shown.map((g, i) => (
              <div key={i} className="sp-group">
                {g.map((p) => (
                  <button key={p.sub ?? 'general'} type="button" className={`sp-item${p.sub === selected ? ' on' : ''}`}
                    data-testid={`sp-${p.sub ?? 'general'}`} aria-current={p.sub === selected ? 'page' : undefined}
                    onClick={() => settings(p.sub)}>
                    <span className="sp-item-icon">{p.icon}</span>
                    <span className="sp-item-label">{p.label}</span>
                  </button>
                ))}
              </div>
            ))}
          </nav>
          <div className="sp-content" key={sub ?? ''}>
            <PanelContext.Provider value={{ nested }}>
              <SettingsPage sub={sub} />
            </PanelContext.Provider>
          </div>
        </div>
      </div>
    </div>
  );
}
