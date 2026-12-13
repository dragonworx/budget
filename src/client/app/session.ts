/**
 * Who is signed in, and their database on this device.
 *
 * Startup works offline: the last signed-in person is remembered, so their
 * data (already on the device) opens without the server, and syncing
 * resumes when the connection returns.
 */
import type { PowerSyncDatabase } from '@powersync/web';
import type { AuthConfigDTO, MeDTO } from '../../shared/types.ts';
import { ApiFailure, api, onSessionEnded } from '../lib/api.ts';
import { createStore } from '../lib/store.ts';
import { connectDatabase, deleteDatabase, openDatabase, trackStatus } from '../sync/database.ts';
import { loader } from './loader.ts';

export type Session =
  | { status: 'loading' }
  | { status: 'signed-out'; reason: 'none' | 'signed-out' | 'expired'; message?: string }
  | { status: 'ready'; me: MeDTO; db: PowerSyncDatabase; firstSyncPending: boolean };

export const session = createStore<Session>({ status: 'loading' });
export const authConfig = createStore<AuthConfigDTO | null>(null);

const ME_KEY = 'budgie.session.v1';
/** Set by an explicit sign-out, so development mode doesn't sign straight back in. */
const SIGNED_OUT_KEY = 'budgie.signedOut';

function cachedMe(): MeDTO | null {
  try {
    const raw = localStorage.getItem(ME_KEY);
    if (!raw) return null;
    const v = JSON.parse(raw) as Partial<MeDTO>;
    return v && typeof v.user?.id === 'string' && typeof v.user.email === 'string' ? (v as MeDTO) : null;
  } catch {
    return null;
  }
}

function remember(me: MeDTO | null): void {
  try {
    if (me) localStorage.setItem(ME_KEY, JSON.stringify(me));
    else localStorage.removeItem(ME_KEY);
  } catch {
    // Offline start won't be available; everything else works.
  }
}

function setSignedOutFlag(on: boolean): void {
  try {
    if (on) localStorage.setItem(SIGNED_OUT_KEY, '1');
    else localStorage.removeItem(SIGNED_OUT_KEY);
  } catch {
    // Ignore.
  }
}

function signedOutFlag(): boolean {
  try {
    return localStorage.getItem(SIGNED_OUT_KEY) === '1';
  } catch {
    return false;
  }
}

let stopStatus: (() => void) | null = null;

async function openFor(me: MeDTO): Promise<void> {
  const current = session.get();
  if (current.status === 'ready' && current.me.user.id === me.user.id) {
    session.set({ ...current, me });
    remember(me);
    return;
  }
  await closeDatabase(false);
  loader().stage('database');
  const db = openDatabase(me.user.id);
  await db.init();
  loader().done('database');
  stopStatus = trackStatus(db);
  remember(me);
  setSignedOutFlag(false);
  const firstSyncPending = !db.currentStatus.hasSynced;
  session.set({ status: 'ready', me, db, firstSyncPending });
  void connectDatabase(db).catch((e: unknown) => {
    // Connecting retries by itself; this only fails on a programming or browser error.
    console.error('[sync] connect failed', e);
  });
  if (firstSyncPending) {
    loader().stage('sync');
    const abort = new AbortController();
    const timer = setTimeout(() => abort.abort(), 20_000);
    try {
      await db.waitForFirstSync({ signal: abort.signal });
    } catch {
      // Slow or offline: show what there is; the sync indicator says it's still going.
    } finally {
      clearTimeout(timer);
    }
    const s = session.get();
    if (s.status === 'ready' && s.db === db) session.set({ ...s, firstSyncPending: !db.currentStatus.hasSynced });
    loader().done('sync');
  } else {
    loader().skip('sync');
  }
}

async function closeDatabase(clear: boolean): Promise<void> {
  const s = session.get();
  if (s.status !== 'ready') return;
  stopStatus?.();
  stopStatus = null;
  try {
    if (clear) {
      await s.db.disconnectAndClear();
      // Deleted rows stay in the file's free pages until it is rebuilt; this matters if the file can't be deleted below.
      await s.db.execute('VACUUM').catch((e: unknown) => console.warn('[sync] could not compact the local database', e));
    } else {
      await s.db.disconnect();
    }
    await s.db.close();
  } catch (e) {
    console.error('[sync] close failed', e);
  }
  if (clear) await deleteDatabase(s.me.user.id);
}

/** Startup: who is signed in (or was, when offline), then their data. */
export async function boot(): Promise<void> {
  loader().stage('session');
  let config: AuthConfigDTO | null = null;
  try {
    config = await api.get<AuthConfigDTO>('/api/auth/config');
    authConfig.set(config);
  } catch (e) {
    if (!(e instanceof ApiFailure && e.offline)) throw e;
  }

  let me: MeDTO | null = null;
  try {
    me = await api.get<MeDTO>('/api/auth/me');
  } catch (e) {
    if (e instanceof ApiFailure && e.status === 401) {
      remember(null);
      if (config?.devLogin && !signedOutFlag()) {
        me = await api.post<MeDTO>('/api/auth/dev-login');
      }
    } else if (e instanceof ApiFailure && (e.offline || e.status >= 500)) {
      me = cachedMe();
      if (!me) throw new Error(e.message);
    } else {
      throw e;
    }
  }
  loader().done('session');
  if (!me) {
    loader().skip('database');
    loader().skip('sync');
    session.set({ status: 'signed-out', reason: 'none' });
    return;
  }
  await openFor(me);
}

/** After a successful sign-in. */
export async function signedIn(me: MeDTO): Promise<void> {
  await openFor(me);
}

export async function devSignIn(): Promise<void> {
  const me = await api.post<MeDTO>('/api/auth/dev-login');
  await openFor(me);
}

/** How many local changes haven't reached the server yet. */
export async function pendingChanges(): Promise<number> {
  const s = session.get();
  if (s.status !== 'ready') return 0;
  const stats = await s.db.getUploadQueueStats();
  return stats.count;
}

/**
 * Signs out and removes this person's data from the device. Needs the
 * server, so a stolen session can't outlive an offline sign-out.
 */
export async function signOut(everywhere = false): Promise<void> {
  await api.post(everywhere ? '/api/auth/logout-all' : '/api/auth/logout');
  await closeDatabase(true);
  remember(null);
  setSignedOutFlag(true);
  session.set({ status: 'signed-out', reason: 'signed-out' });
}

/** The server no longer accepts this session (expired, revoked or disabled). */
function sessionEnded(): void {
  const s = session.get();
  if (s.status !== 'ready') return;
  // The data stays on the device: signing in again picks up where it left off,
  // including changes not yet uploaded.
  void closeDatabase(false);
  remember(null);
  session.set({ status: 'signed-out', reason: 'expired', message: 'Your session has ended. Please sign in again.' });
}

onSessionEnded(sessionEnded);
