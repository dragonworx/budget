/**
 * The device's database: one SQLite file per person (so people sharing a
 * device never see each other's data), kept in sync with the server by
 * PowerSync. Reads are local and instant; writes are local first and upload
 * in the background.
 */
import {
  type Authenticator,
  PowerSyncDatabase,
  type SyncStatus,
  SyncStreamConnectionMethod,
  WASQLiteVFS,
} from '@powersync/web';
import type { SyncTokenDTO } from '../../shared/types.ts';
import { api } from '../lib/api.ts';
import { createStore } from '../lib/store.ts';
import { AppSchema } from './schema.ts';
import { createUploader } from './uploader.ts';

/** PowerSync's prebuilt worker (served from node_modules by the app server). */
const WORKER = '/@powersync/worker/worker.js?v=2.7.2';

/**
 * OPFS where the browser offers it (fast, durable), else IndexedDB. The
 * choice is remembered per person so a browser update never silently starts
 * them on an empty database.
 */
function storageFor(userId: string): WASQLiteVFS | 'auto' {
  const key = `budgie.db.vfs.${userId}`;
  try {
    const saved = localStorage.getItem(key);
    if (saved === 'auto' || saved === WASQLiteVFS.IDBBatchAtomicVFS) return saved;
  } catch {
    // Fall through to detection.
  }
  const opfs = window.isSecureContext && typeof navigator.storage?.getDirectory === 'function';
  const pick: WASQLiteVFS | 'auto' = opfs ? 'auto' : WASQLiteVFS.IDBBatchAtomicVFS;
  try {
    localStorage.setItem(key, pick);
  } catch {
    // Not remembered: detection gives the same answer next time anyway.
  }
  return pick;
}

function fileFor(userId: string): string {
  return `budgie-${userId}.sqlite`;
}

export function openDatabase(userId: string): PowerSyncDatabase {
  return new PowerSyncDatabase({
    schema: AppSchema,
    database: { dbFilename: fileFor(userId), vfs: storageFor(userId), worker: WORKER },
    sync: { worker: WORKER },
  });
}

/**
 * Removes a person's closed database from the device: the OPFS file (kept in PowerSync's
 * folder) or the IndexedDB one. Best effort: another open tab may still hold it, in which
 * case the emptied file stays until that tab closes it.
 */
export async function deleteDatabase(userId: string): Promise<void> {
  const name = fileFor(userId);
  if (typeof navigator.storage?.getDirectory === 'function') {
    try {
      const root = await navigator.storage.getDirectory();
      const folder = await root.getDirectoryHandle('powersync').catch(() => null);
      await folder?.removeEntry(name, { recursive: true });
    } catch (e) {
      if (!(e instanceof DOMException && e.name === 'NotFoundError')) console.warn('[sync] could not delete the local database', e);
    }
  }
  await new Promise<void>((resolve) => {
    try {
      const r = indexedDB.deleteDatabase(name);
      r.onsuccess = r.onerror = r.onblocked = () => resolve();
    } catch {
      resolve();
    }
  });
}

/** Sync tokens, cached until shortly before they expire. */
class TokenAuthenticator implements Authenticator {
  private cached: { token: string; expiresAt: number } | null = null;

  async resolveCredentials(): Promise<string> {
    if (this.cached && this.cached.expiresAt - Date.now() > 60_000) return this.cached.token;
    const t = await api.get<SyncTokenDTO>('/api/powersync/token');
    this.cached = { token: t.token, expiresAt: Date.parse(t.expiresAt) };
    return t.token;
  }

  invalidateCredentials(): void {
    this.cached = null;
  }
}

export async function connectDatabase(db: PowerSyncDatabase): Promise<void> {
  await db.connect({
    powerSyncEndpoint: `${location.origin}/powersync`,
    authenticator: new TokenAuthenticator(),
    upload: createUploader(),
    connectionMethod: SyncStreamConnectionMethod.HTTP,
    retryDelayMs: 5000,
    crudUploadThrottleMs: 250,
  });
}

/** The latest sync status, for components outside PowerSync's React context. */
export const syncStatus = createStore<SyncStatus | null>(null);

export function trackStatus(db: PowerSyncDatabase): () => void {
  syncStatus.set(db.currentStatus);
  return db.registerListener({ statusChanged: (s) => syncStatus.set(s) });
}
