/** The app frame: header, sync status, account menu, offline banner. */
import type { PowerSyncDatabase, SyncStatus } from '@powersync/web';
import { type ReactNode, useEffect, useState } from 'react';
import { Link, useLocation } from 'wouter';
import { NavLockup } from '../brand/Brand.tsx';
import { useSyncIssues, useUnseenIssueCount } from '../data/hooks.ts';
import { useOnline } from '../lib/hooks.ts';
import { reportError } from '../lib/notices.ts';
import { useStore } from '../lib/store.ts';
import { syncStatus } from '../sync/database.ts';
import { clearIssues, markIssuesSeen } from '../sync/writes.ts';
import { Button, IconButton } from '../ui/Button.tsx';
import { confirm } from '../ui/confirm.tsx';
import { Menu, MenuItem, MenuLabel, MenuSeparator } from '../ui/Menu.tsx';
import { Avatar, Callout } from '../ui/misc.tsx';
import { Sheet } from '../ui/Sheet.tsx';
import { canGoBack } from './history.ts';
import { useSession } from './hooks.ts';
import { pendingChanges, signOut } from './session.ts';

export function AppHeader({ back, title, children }: { back?: string; title?: ReactNode; children?: ReactNode }) {
  const [, navigate] = useLocation();
  return (
    <header className="app-header">
      {back ? (
        <IconButton icon="back" label="Back" onClick={() => (canGoBack() ? window.history.back() : navigate(back, { replace: true }))} />
      ) : (
        <Link href="/" className="brand-link" aria-label="Budgie home">
          <NavLockup height={30} />
        </Link>
      )}
      {title && <div className="title grow">{title}</div>}
      {!title && <span className="spacer" />}
      {children}
      <SyncPill />
      <UserMenu />
    </header>
  );
}

export function usePendingCount(db: PowerSyncDatabase, status: SyncStatus | null): number {
  const [n, setN] = useState(0);
  useEffect(() => {
    let alive = true;
    const poll = () =>
      db
        .getUploadQueueStats()
        .then((s) => alive && setN(s.count))
        .catch(() => {});
    void poll();
    const t = setInterval(poll, 4000);
    return () => {
      alive = false;
      clearInterval(t);
    };
  }, [db, status]);
  return n;
}

type PillState = 'synced' | 'syncing' | 'offline' | 'error' | 'issues';

/** Whether syncing is failing: an upload that failed, or no connection because the last attempt failed. */
function failing(status: SyncStatus | null): boolean {
  return !!status && (!!status.uploadError || (!!status.downloadError && !status.connected));
}

/** How long a failure must last, while online, before it is reported: retries clear most (coming back online, a blip). */
const PROBLEM_AFTER_MS = 5000;

/** Whether `active` has stayed true for `ms`. */
function useLasting(active: boolean, ms: number): boolean {
  const [lasting, setLasting] = useState(false);
  useEffect(() => {
    if (!active) {
      setLasting(false);
      return;
    }
    const t = setTimeout(() => setLasting(true), ms);
    return () => clearTimeout(t);
  }, [active, ms]);
  return active && lasting;
}

function pillState(
  status: SyncStatus | null,
  online: boolean,
  pending: number,
  issues: number,
  problem: boolean,
): { state: PillState; label: string } {
  if (issues > 0) return { state: 'issues', label: `${issues} not saved` };
  if (!online) return { state: 'offline', label: pending > 0 ? `Offline · ${pending} to sync` : 'Offline' };
  if (!status) return { state: 'syncing', label: 'Starting' };
  if (problem) return { state: 'error', label: 'Sync problem' };
  if (failing(status)) return { state: 'syncing', label: 'Reconnecting' };
  if (!status.connected) return { state: status.connecting ? 'syncing' : 'offline', label: status.connecting ? 'Connecting' : 'Not connected' };
  if (pending > 0 || status.uploading) return { state: 'syncing', label: pending > 0 ? `Saving ${pending}` : 'Saving' };
  if (status.downloading || !status.hasSynced) return { state: 'syncing', label: 'Syncing' };
  return { state: 'synced', label: 'Synced' };
}

export function SyncPill() {
  const { db } = useSession();
  const status = useStore(syncStatus);
  const online = useOnline();
  const pending = usePendingCount(db, status);
  const issues = useUnseenIssueCount();
  const problem = useLasting(online && failing(status), PROBLEM_AFTER_MS);
  const [open, setOpen] = useState(false);
  const { state, label } = pillState(status, online, pending, issues, problem);
  return (
    <>
      <button type="button" className="sync-pill" data-state={state} onClick={() => setOpen(true)} aria-label={`Sync status: ${label}`}>
        <span className="led" aria-hidden="true" />
        <span className="hide-mobile">{label}</span>
      </button>
      {open && <SyncSheet status={status} online={online} pending={pending} onClose={() => setOpen(false)} />}
    </>
  );
}

function ago(d: Date | undefined): string {
  if (!d) return 'never';
  const s = Math.round((Date.now() - d.getTime()) / 1000);
  if (s < 10) return 'just now';
  if (s < 60) return `${s}s ago`;
  if (s < 3600) return `${Math.round(s / 60)} min ago`;
  if (s < 86400) return `${Math.round(s / 3600)} h ago`;
  return d.toLocaleString();
}

export function SyncSheet({ status, online, pending, onClose }: { status: SyncStatus | null; online: boolean; pending: number; onClose: () => void }) {
  const { db } = useSession();
  const issues = useSyncIssues();
  useEffect(() => {
    void markIssuesSeen(db);
  }, [db, issues.length]);
  const err = status?.uploadError ?? status?.downloadError;
  return (
    <Sheet open onClose={onClose} title="Sync" width={520}>
      <div className="stack loose">
        <dl className="kv">
          <dt>Connection</dt>
          <dd>{!online ? 'Offline' : status?.connected ? 'Connected' : status?.connecting ? 'Connecting…' : 'Not connected'}</dd>
          <dt>Last synced</dt>
          <dd>{ago(status?.lastSyncedAt)}</dd>
          <dt>Changes waiting to upload</dt>
          <dd>{pending}</dd>
        </dl>
        {!online && <Callout icon="cloudOff">You're offline. Your changes are saved on this device and upload when you're back online.</Callout>}
        {err && online && (
          <Callout tone="warning">
            <b>Sync is retrying.</b> {err.message}
          </Callout>
        )}
        <div className="stack">
          <div className="row">
            <div className="section-title grow">Changes the server didn't accept</div>
            {issues.length > 0 && (
              <Button size="sm" variant="ghost" onClick={() => void clearIssues(db)}>
                Clear
              </Button>
            )}
          </div>
          {issues.length === 0 ? (
            <p className="muted" style={{ fontSize: 14 }}>
              None. Everything you changed was saved.
            </p>
          ) : (
            <div className="list">
              {issues.map((i) => (
                <div className="item" key={i.id}>
                  <div className="grow">
                    <div style={{ fontWeight: 600 }}>Your change to {i.summary ?? 'a record'} wasn't saved</div>
                    <div className="sub">{i.message}</div>
                    <div className="sub faint">{i.at ? new Date(i.at).toLocaleString() : ''}</div>
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>
      </div>
    </Sheet>
  );
}

/** Signs out after a warning about changes that haven't uploaded yet. */
export async function signOutFlow(everywhere: boolean): Promise<void> {
  try {
    const n = await pendingChanges();
    if (n > 0) {
      const ok = await confirm({
        title: 'Sign out with unsaved changes?',
        message: `${n} change${n === 1 ? " hasn't" : "s haven't"} reached the server yet. Signing out removes ${n === 1 ? 'it' : 'them'} from this device.`,
        confirmLabel: 'Sign out anyway',
        danger: true,
      });
      if (!ok) return;
    } else if (everywhere) {
      const ok = await confirm({
        title: 'Sign out everywhere?',
        message: 'Every device and browser signed in to your account is signed out, including this one.',
        confirmLabel: 'Sign out everywhere',
        danger: true,
      });
      if (!ok) return;
    }
    await signOut(everywhere);
  } catch (e) {
    reportError(e, "Couldn't sign out");
  }
}

export function UserMenu() {
  const { me } = useSession();
  const [, navigate] = useLocation();
  const u = me.user;
  return (
    <Menu
      label="Account"
      trigger={(p) => (
        <button type="button" {...p} className="icon-btn" aria-label="Account">
          <Avatar name={u.name} email={u.email} picture={u.pictureUrl} size="sm" />
        </button>
      )}
    >
      <MenuLabel>{u.email}</MenuLabel>
      <MenuItem icon="home" onSelect={() => navigate('/')}>
        Streams
      </MenuItem>
      <MenuItem icon="settings" onSelect={() => navigate('/settings')}>
        Settings
      </MenuItem>
      {u.isAdmin && (
        <MenuItem icon="shield" onSelect={() => navigate('/admin')}>
          Administration
        </MenuItem>
      )}
      <MenuSeparator />
      <MenuItem icon="logout" onSelect={() => void signOutFlow(false)}>
        Sign out
      </MenuItem>
    </Menu>
  );
}

export function OfflineBanner() {
  const online = useOnline();
  if (online) return null;
  return (
    <div className="banner" role="status">
      You're offline. Changes are saved on this device and sync when you reconnect.
    </div>
  );
}
