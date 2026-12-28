import { useEffect } from 'react';
import { L } from '@twimshelf/core';
import { ChevronDown, Scale, Columns3 } from 'lucide-react';
import { Button } from '../../components/ui';
import { mascotEnabled, setMascotEnabled } from '../../components/Mascot';
import { clawdLicense } from '../../components/clawdIcons';
import { alertMessage } from '../../components/pickers';
import { Select } from '../../components/libraryControls';
import { useStore } from '../../lib/hooks';
import TagsPage from '../TagsPage';
import { cardDensities, cardDensity, setCardDensity } from '../browse/density';
import AIPage from './AIPage';
import { enableAutoTagging } from './aiTagging';
import DownloadsPage from './DownloadsPage';
import ReportPage from './ReportPage';
import ExtensionPage from './ExtensionPage';
import ImportRecordsPage from './ImportRecordsPage';
import { AboutPage, ProblemsPage, StoragePage, WipePage } from './MaintenancePages';
import OptimizeStoragePage from './OptimizeStoragePage';
import ModelHubPage from './ModelHubPage';
import { Card, CardRow, RowDivider, SectionGroup, settings, SettingsScreen, ToggleRow } from './settingsControls';
import SyncPage from './SyncPage';
import TransferPage from './TransferPage';

const pages = {
  downloads: DownloadsPage,
  'import-backup': TransferPage,
  tags: () => <TagsPage back={() => settings()} />,
  ai: AIPage,
  sync: SyncPage,
  extension: ExtensionPage,
  display: DisplayPage,
  storage: StoragePage,
  about: AboutPage,
  report: ReportPage,
  problems: ProblemsPage,
  'import-records': ImportRecordsPage,
  'model-hub': ModelHubPage,
  'optimize-storage': OptimizeStoragePage,
  'clear-all-data': WipePage,
};

export default function SettingsPage({ sub }: { sub?: string }) {
  useEffect(enableAutoTagging, []);

  if (sub && Object.hasOwn(pages, sub)) {
    const Screen = pages[sub as keyof typeof pages];
    return <Screen key={sub} />;
  }

  // no overview page: the panel opens on its first place
  return <DownloadsPage />;
}

function DisplayPage() {
  const density = useStore(cardDensity);
  const mascot = useStore(mascotEnabled);

  return (
    <SettingsScreen title={L('settings.display')}>
      <SectionGroup title={L('cards.title')}>
      <Card spacing={14}>
        <CardRow
          icon={<Columns3 size={15} />}
          color="teal"
          title={L('cards.section')}
          trailing={(
            <span className="browse-card-density">
              <Select
                label={L('cards.section')}
                value={density}
                options={cardDensities.map((value) => ({ value, label: L(`cards.${value}`) }))}
                onChange={(value) => {
                  const selected = cardDensities.find((option) => option === value);
                  if (selected) setCardDensity(selected);
                }}
              />
              <ChevronDown className="browse-card-density-arrow" size={14} strokeWidth={1.8} aria-hidden="true" />
            </span>
          )}
        />
      </Card>
      </SectionGroup>

      <SectionGroup title={L('mascot.title')}>
      <Card spacing={14}>
        <ToggleRow
          mascot="settings"
          alwaysMascot
          color="orange"
          title={L('mascot.toggle')}
          checked={mascot}
          onChange={setMascotEnabled}
        />
        <RowDivider inset={42} />
        <CardRow
          icon={<Scale size={15} />}
          color="gray"
          title={L('mascot.licenses')}
          trailing={(
            <Button onClick={() => void alertMessage(L('mascot.licenses'), `${L('mascot.footer')}\n\n${clawdLicense}`)}>
              {L('common.view')}
            </Button>
          )}
        />
      </Card>
      </SectionGroup>
    </SettingsScreen>
  );
}
