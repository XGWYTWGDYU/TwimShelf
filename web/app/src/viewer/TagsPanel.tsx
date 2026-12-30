// The tags of the media on screen, open beside it (ViewerTagsView.swift): adding, approving,
// removing, and taking the last steps back.
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Check, Plus, Sparkles, Tag, X } from 'lucide-react';
import { L, type FeedItem, type MediaScope, type TagCount, type TagView } from '@twimshelf/core';
import { action, addTag, isAI, isUser, removeTag, undo } from '../lib/actions';
import { core } from '../lib/core';
import { useStore } from '../lib/hooks';
import { libraryChanged, libraryVersion } from '../lib/library';
import { searchFor } from '../lib/search';
import { suggestTags } from '../lib/tagSuggestions';
import { openMenu } from '../components/Menu';
import { toast } from '../components/toast';
import { tagMenu } from '../pages/browse/cardMenu';

interface Step { text: string; undo: () => Promise<void> }

/** What a media's tags are now (the viewer's list is from when it opened). */
export async function readTags(item: FeedItem): Promise<TagView[]> {
  const rows = await core.read<[string, number][]>(core.b.tl_media_tags(item.media_id));
  const models = new Map(item.tags.map((t) => [t.label, t.models]));
  return rows.map(([label, origin]) => ({ label, origin, models: models.get(label) ?? [] }));
}

export function TagsPanel({ item, tags, onClose }: { item: FeedItem; tags: TagView[]; onClose: () => void }) {
  const version = useStore(libraryVersion);
  const [text, setText] = useState('');
  const [whole, setWhole] = useState(false);
  const [all, setAll] = useState<TagCount[]>([]);
  const [scope, setScope] = useState<MediaScope | null>(null);
  const [steps, setSteps] = useState<Step[]>([]);
  const field = useRef<HTMLInputElement>(null);
  useEffect(() => {
    let live = true;
    core.read<TagCount[]>(core.b.tl_all_tags()).then((t) => live && setAll(t), () => {});
    core.read<MediaScope>(core.b.tl_post_scope(item.post_id)).then((s) => live && setScope(s), () => {});
    return () => { live = false; };
  }, [item.post_id, version]);

  const count = item.post_id.startsWith('loose:') ? 1 : scope?.ids.length ?? 1;
  const targets = whole && scope && count > 1 ? scope.ids : [item.media_id];
  const covered = useCallback((label: string) => targets.filter((id) => scope?.user_tags[id]?.includes(label)).length, [targets, scope]);
  const q = text.trim().toLowerCase();
  const offered = useMemo(() => (q ? suggestTags(all, q, (l) => covered(l) === targets.length).slice(0, 8) : []), [all, q, covered, targets.length]);
  const creatable = q !== '' && !all.some((t) => t.label.toLowerCase() === q) && covered(q) < targets.length;

  const failed = (e: unknown) => toast(e instanceof Error ? L(e.message) : L('common.notDone'));
  const did = (step: Step) => setSteps((s) => [...s, step]);
  const add = async (raw: string) => {
    const label = raw.trim().toLowerCase();
    if (!label) return;
    try {
      const receipt = await action('tag', targets.length > 1 ? { posts: [item.post_id], label } : { media: targets, label });
      setText('');
      if (receipt.changes.length) did({ text: L('tag.added', label), undo: async () => { await undo(receipt); } });
      libraryChanged();
    } catch (e) { failed(e); }
    field.current?.focus();
  };
  const approve = async (list: TagView[]) => {
    try { for (const t of list) await addTag(item, t.label); } catch (e) { failed(e); }
    libraryChanged();
  };
  const remove = async (t: TagView) => {
    try { await removeTag(item, t.label); } catch (e) { failed(e); return; }
    did({ text: L('tag.deleted', t.label), undo: async () => {
      // the same origin back (yours, an AI's, or both)
      if (isAI(t.origin)) await addTag(item, t.label, true);
      if (isUser(t.origin)) await addTag(item, t.label);
    } });
    libraryChanged();
  };
  const last = steps[steps.length - 1];
  const takeBack = async () => {
    setSteps((s) => s.slice(0, -1));
    try { await last.undo(); } catch (e) { failed(e); }
    libraryChanged();
  };

  const pending = tags.filter((t) => isAI(t.origin) && !isUser(t.origin));
  const mine = tags.filter((t) => isUser(t.origin));
  const row = (t: TagView, approving: boolean) => (
    <li key={t.label} className="viewer-tag" title={t.models.length ? L('tag.sourceLineModels', t.label, isUser(t.origin) ? L('tag.source.both') : 'AI', t.models.join(L('list.separator'))) : t.label}
      onContextMenu={(e) => { e.preventDefault(); e.stopPropagation(); openMenu(e, tagMenu({ ...item, tags }, t, { addKeys: (keys) => void searchFor(keys) })); }}>
      <span className={`viewer-tag-dot ${isUser(t.origin) && isAI(t.origin) ? 'approved' : isAI(t.origin) ? 'ai' : 'mine'}`} />
      <span className="viewer-tag-label">{t.label}</span>
      {approving && <button className="viewer-tag-btn approve" title={L('card.menu.approve')} aria-label={L('format.labelValue', L('card.menu.approve'), t.label)} onClick={() => void approve([t])}><Check size={15} strokeWidth={2.4} /></button>}
      <button className="viewer-tag-btn" title={L('card.menu.deleteTag')} aria-label={L('format.labelValue', L('card.menu.deleteTag'), t.label)} onClick={() => void remove(t)}><X size={15} strokeWidth={2.2} /></button>
    </li>
  );
  return (
    <>
      <header className="viewer-tags-head">
        <h2>{L('viewer.tags')}</h2>
        <button className="viewer-tag-btn" title={L('viewer.tags.close')} aria-label={L('viewer.tags.close')} onClick={onClose}><X size={16} strokeWidth={2.2} /></button>
      </header>
      <div className="viewer-tags-add">
        <div className="viewer-tags-field">
          <Plus size={15} />
          <input ref={field} value={text} placeholder={L('card.addTag')} aria-label={L('card.addTag')} spellCheck={false} autoComplete="off"
            onChange={(e) => setText(e.target.value)}
            onKeyDown={(e) => {
              if (e.nativeEvent.isComposing) return;
              if (e.key === 'Enter') void add(text);
              else if (e.key === 'Escape') { e.stopPropagation(); onClose(); }
            }} />
          {text && <button className="viewer-tag-btn" aria-label={L('common.clear')} onClick={() => { setText(''); field.current?.focus(); }}><X size={13} strokeWidth={2.4} /></button>}
        </div>
        {count > 1 && (
          <div className="viewer-tags-scope" role="radiogroup" aria-label={L('tagPicker.title')}>
            <button role="radio" aria-checked={!whole} onClick={() => setWhole(false)}>{L('tagPicker.thisMedia')}</button>
            <button role="radio" aria-checked={whole} onClick={() => setWhole(true)}>{L('tagPicker.wholePost', count)}</button>
          </div>
        )}
      </div>
      <div className="viewer-tags-list">
        {(creatable || offered.length > 0) && (
          <div className="viewer-tags-offered">
            {creatable && <button onClick={() => void add(text)}><Plus size={14} /><span>{L('tagPicker.create', q)}</span></button>}
            {offered.map((t) => (
              <button key={t.label} onClick={() => void add(t.label)}>
                {t.ai > 0 && t.user === 0 ? <Sparkles size={14} /> : <Tag size={14} />}
                <span>{t.label}</span>
                {targets.length > 1 && <small>{L('tagPicker.tagged', covered(t.label), targets.length)}</small>}
              </button>
            ))}
          </div>
        )}
        {pending.length > 0 && (
          <section>
            <div className="viewer-tags-title"><h3>{L('viewer.tags.pending')}</h3><button onClick={() => void approve(pending)}>{L('viewer.tags.approveAll')}</button></div>
            <ul>{pending.map((t) => row(t, true))}</ul>
          </section>
        )}
        {mine.length > 0 && (
          <section>
            <div className="viewer-tags-title"><h3>{L('viewer.tags.mine')}</h3></div>
            <ul>{mine.map((t) => row(t, false))}</ul>
          </section>
        )}
        {tags.length === 0 && !q && <p className="viewer-tags-empty">{L('viewer.tags.empty')}</p>}
      </div>
      {last && <div className="viewer-tags-undo" role="status"><span>{last.text}</span><button onClick={() => void takeBack()}>{L('common.undo')}</button></div>}
    </>
  );
}
