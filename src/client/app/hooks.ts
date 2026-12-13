import type { PowerSyncDatabase } from '@powersync/web';
import type { MeDTO } from '../../shared/types.ts';
import { useStore } from '../lib/store.ts';
import { session } from './session.ts';

/** The signed-in person and their database (only inside the signed-in app). */
export function useSession(): { me: MeDTO; db: PowerSyncDatabase; firstSyncPending: boolean } {
  const s = useStore(session);
  if (s.status !== 'ready') throw new Error('Not signed in');
  return s;
}
