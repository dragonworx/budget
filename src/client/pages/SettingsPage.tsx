/** Appearance, account, this device's data and sync, backups. */
import { useEffect, useState } from 'react';
import { AppHeader, SyncSheet, signOutFlow, usePendingCount } from '../app/Shell.tsx';
import { useSession } from '../app/hooks.ts';
import { authConfig } from '../app/session.ts';
import { type ThemePref, useThemePref } from '../app/theme.ts';
import { useSyncIssues } from '../data/hooks.ts';
import { useOnline } from '../lib/hooks.ts';
import { useStore } from '../lib/store.ts';
import { syncStatus } from '../sync/database.ts';
import { Button } from '../ui/Button.tsx';
import { Segmented } from '../ui/fields.tsx';
import { Avatar } from '../ui/misc.tsx';
import { BackupPanel } from './BackupPanel.tsx';

function storageEstimate(): Promise<{ usage: number; quota: number; persisted: boolean } | null> {
  if (!navigator.storage?.estimate) return Promise.resolve(null);
  return Promise.all([navigator.storage.estimate(), navigator.storage.persisted?.() ?? Promise.resolve(false)])
    .then(([e, persisted]) => ({ usage: e.usage ?? 0, quota: e.quota ?? 0, persisted }))
    .catch(() => null);
}

function mb(bytes: number): string {
  return bytes < 1024 * 1024 ? `${Math.max(1, Math.round(bytes / 1024))} KB` : `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

export function SettingsPage() {
  const { me, db } = useSession();
  const [theme, setTheme] = useThemePref();
  const config = useStore(authConfig);
  const status = useStore(syncStatus);
  const online = useOnline();
  const pending = usePendingCount(db, status);
  const issues = useSyncIssues();
  const [syncOpen, setSyncOpen] = useState(false);
  const [storage, setStorage] = useState<Awaited<ReturnType<typeof storageEstimate>>>(null);
  useEffect(() => {
    void storageEstimate().then(setStorage);
  }, []);
  const u = me.user;

  return (
    <>
      <AppHeader back="/" title="Settings" />
      <main className="page narrow stack loose">
        <section className="settings-section">
          <h2>Appearance</h2>
          <Segmented<ThemePref>
            label="Theme"
            value={theme}
            onChange={setTheme}
            options={[
              { value: 'system', label: 'System', icon: 'monitor' },
              { value: 'dark', label: 'Dark', icon: 'moon' },
              { value: 'light', label: 'Light', icon: 'sun' },
            ]}
          />
        </section>

        <section className="settings-section">
          <h2>Account</h2>
          <div className="list">
            <div className="item">
              <Avatar name={u.name} email={u.email} picture={u.pictureUrl} />
              <div className="grow">
                <div style={{ fontWeight: 650 }}>{u.name ?? u.email}</div>
                <div className="sub">
                  {u.email}
                  {u.isAdmin && ' · Administrator'}
                  {me.devSession && ' · Development sign-in'}
                </div>
              </div>
            </div>
          </div>
          <div className="row wrap">
            <Button icon="logout" onClick={() => void signOutFlow(false)}>
              Sign out
            </Button>
            <Button variant="ghost" onClick={() => void signOutFlow(true)}>
              Sign out everywhere
            </Button>
          </div>
          <p>Signing out removes your data from this device. It stays safe on the server.</p>
        </section>

        <section className="settings-section">
          <h2>This device</h2>
          <div className="list">
            <button type="button" className="item" onClick={() => setSyncOpen(true)}>
              <div className="grow">
                <div style={{ fontWeight: 600 }}>Sync</div>
                <div className="sub">
                  {!online ? 'Offline' : status?.connected ? 'Connected' : 'Connecting…'}
                  {status?.lastSyncedAt && ` · last synced ${status.lastSyncedAt.toLocaleTimeString()}`}
                  {pending > 0 && ` · ${pending} change${pending === 1 ? '' : 's'} waiting`}
                  {issues.length > 0 && ` · ${issues.length} not saved`}
                </div>
              </div>
            </button>
            <div className="item">
              <div className="grow">
                <div style={{ fontWeight: 600 }}>Storage</div>
                <div className="sub">
                  Your streams are kept on this device so they open instantly and work offline.
                  {storage && ` Using ${mb(storage.usage)}${storage.persisted ? '' : ' (the browser may clear it if space runs low; it re-syncs).'}`}
                </div>
              </div>
            </div>
          </div>
        </section>

        <section className="settings-section">
          <h2>Backup and restore</h2>
          <p>
            Download every stream you own, with its categories and transactions, as a file. Restoring a file replaces the streams you own with the
            ones in it.
          </p>
          <BackupPanel scope="personal" />
        </section>

        <section className="settings-section">
          <h2>About</h2>
          <p>
            Budgie {config?.version ?? ''} · {config?.env ?? ''}
          </p>
        </section>
      </main>
      {syncOpen && <SyncSheet status={status} online={online} pending={pending} onClose={() => setSyncOpen(false)} />}
    </>
  );
}
