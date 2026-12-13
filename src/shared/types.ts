/**
 * Domain and API types shared by the server and the client. Dates are ISO
 * `YYYY-MM-DD` strings, money is integer cents, timestamps are ISO 8601 UTC.
 *
 * Stream data reaches devices through PowerSync as rows (see rows.ts); the
 * client turns those rows into the DTOs below. The REST API only carries
 * accounts, sharing, administration and backups.
 */
import type { FreqRule } from './recurrence.ts';

export type Role = 'owner' | 'editor' | 'viewer';
export type ShareRole = Exclude<Role, 'owner'>;
export type Direction = 'credit' | 'debit';
/**
 * standard: money in or out of one stream.
 * transfer: money moving from `streamId` (out) to `toStreamId` (in); one row, two streams.
 * sync:     pins the stream's balance at the START of its day to `amountCents` (signed).
 * loan:     a once-off debit of the principal (`amountCents`) on `startDate` whose
 *           `loan` terms make the stream accrue and charge interest (see loan.ts).
 */
export type EventKind = 'standard' | 'transfer' | 'sync' | 'loan';

const ROLE_RANK: Record<Role, number> = { viewer: 1, editor: 2, owner: 3 };

/** True when `role` grants at least `needed`. */
export function roleAtLeast(role: Role | null | undefined, needed: Role): boolean {
  return role != null && ROLE_RANK[role] >= ROLE_RANK[needed];
}

// ---------------------------------------------------------------------------
// Accounts

export interface UserDTO {
  id: string;
  email: string;
  name: string | null;
  pictureUrl: string | null;
  isAdmin: boolean;
}

export interface MeDTO {
  user: UserDTO;
  /** The session was created by the development sign-in. */
  devSession: boolean;
}

export interface AuthConfigDTO {
  env: 'development' | 'production' | 'test';
  googleClientId: string | null;
  devLogin: boolean;
  version: string;
}

export interface PersonDTO {
  id: string;
  email: string;
  name: string | null;
  pictureUrl: string | null;
}

/** Credentials for the PowerSync Service. */
export interface SyncTokenDTO {
  token: string;
  /** Path (same origin) or URL of the PowerSync endpoint. */
  endpoint: string;
  expiresAt: string;
}

// ---------------------------------------------------------------------------
// Stream data (built from synced rows on the device)

export interface StreamDTO {
  id: string;
  ownerId: string;
  name: string;
  /** "#RRGGBB" */
  color: string;
  seedDate: string;
  seedCents: number;
  /** Balances below this show as an alert on the timeline. */
  alertCents: number;
  createdAt: string;
  updatedAt: string;
}

export interface MemberDTO {
  id: string;
  streamId: string;
  userId: string;
  role: Role;
  /** This person's own order of their streams. */
  position: number;
  email: string;
  name: string | null;
  pictureUrl: string | null;
  createdAt: string;
}

export interface CategoryDTO {
  id: string;
  streamId: string;
  parentId: string | null;
  name: string;
  color: string;
  hidden: boolean;
  position: number;
  /** The Sync category: cannot be renamed, nested, hidden or deleted. */
  system: boolean;
}

export interface FrequencyDTO {
  rule: FreqRule;
  interval: number;
  days: number[];
}

export type EndDTO = { mode: 'never' } | { mode: 'until'; until: string } | { mode: 'count'; count: number };

export interface ExceptionDTO {
  id: string;
  date: string;
  /** Skip this occurrence (no balance effect). */
  skip: boolean;
  /** Replacement amount for this occurrence (when not skipped). */
  amountCents: number | null;
  /** Replacement direction (standard transactions only). */
  direction: Direction | null;
}

export interface EventDTO {
  id: string;
  /** The stream the money leaves (transfer) or belongs to (standard / sync). */
  streamId: string;
  kind: EventKind;
  categoryId: string;
  label: string | null;
  /** standard: credit/debit. transfer: always debit (from `streamId`'s side). sync: credit. */
  direction: Direction;
  /** Magnitude (standard / transfer) or the pinned balance, signed (sync). */
  amountCents: number;
  startDate: string;
  frequency: FrequencyDTO;
  end: EndDTO;
  enabled: boolean;
  /** Transfers: the receiving stream and its category. */
  toStreamId: string | null;
  toCategoryId: string | null;
  /** Loans: the terms as JSON text (LoanTerms, see loan.ts); else null. */
  loan: string | null;
  /** Loans: the offset account's stream (reducing-balance loans only); else null. */
  offsetStreamId: string | null;
  position: number;
  createdAt: string;
  updatedAt: string;
  createdBy: string | null;
  updatedBy: string | null;
  exceptions: ExceptionDTO[];
}

/** A stream at the other end of a transfer, as the stream `streamId` sees it. */
export interface PeerDTO {
  streamId: string;
  peerId: string;
  name: string;
  color: string;
}

// ---------------------------------------------------------------------------
// Uploads: a device's local changes, one client transaction per request.

/** Tables devices may change. */
export const WRITABLE_TABLES = ['streams', 'stream_members', 'categories', 'events', 'event_exceptions'] as const;
export type WritableTable = (typeof WRITABLE_TABLES)[number];

export type CrudOpKind = 'PUT' | 'PATCH' | 'DELETE';

export interface UploadOp {
  op: CrudOpKind;
  table: string;
  id: string;
  /** PUT: the row's columns. PATCH: the changed columns. DELETE: none. */
  data?: Record<string, unknown> | null;
}

export interface UploadRequest {
  /** The data epoch the changes were made against (see app_state). */
  epoch: number;
  /** The device's transaction id, for diagnostics. */
  txId: number | null;
  ops: UploadOp[];
}

export type UploadResult =
  /** Committed (or already applied: uploads are idempotent). */
  | { status: 'applied' }
  /** Can never succeed: the device drops the change, and the synced copy replaces its own. */
  | { status: 'rejected'; code: string; message: string; opIndex: number | null }
  /** Temporary failure: the device retries later. */
  | { status: 'retry'; code: string; message: string }
  /** The data was restored from a backup since the change was made. */
  | { status: 'stale'; epoch: number };

// ---------------------------------------------------------------------------
// Sharing

export interface InviteDTO {
  id: string;
  streamId: string;
  email: string;
  role: ShareRole;
  invitedBy: PersonDTO | null;
  createdAt: string;
  expiresAt: string;
  /** Present only when the invite is created or its link renewed. */
  url?: string;
}

export type InviteStatus = 'pending' | 'accepted' | 'revoked' | 'expired';

export interface InvitePreviewDTO {
  streamId: string;
  streamName: string;
  role: ShareRole;
  invitedBy: PersonDTO | null;
  email: string;
  expiresAt: string;
  status: InviteStatus;
  /** The signed-in person's email differs from the invite's. */
  emailMismatch: boolean;
  alreadyMember: boolean;
}

// ---------------------------------------------------------------------------
// Administration

export interface AdminUserDTO extends UserDTO {
  disabled: boolean;
  createdAt: string;
  lastLoginAt: string | null;
  streamCount: number;
}

export interface AllowEntryDTO {
  pattern: string;
  createdAt: string;
}

// ---------------------------------------------------------------------------
// Backups

export type BackupScope = 'full' | 'personal';

export interface BackupSummaryDTO {
  scope: BackupScope;
  exportedAt: string;
  appVersion: string;
  counts: Record<string, number>;
}

export interface RestoreResultDTO {
  scope: BackupScope;
  counts: Record<string, number>;
  /** The file on the server holding a copy of the data the restore replaced. */
  safetyBackup: string | null;
  /** Notes about things that could not be restored as they were. */
  notes: string[];
}

// ---------------------------------------------------------------------------
// Errors

/** API error body. `fields` maps a field path to its message. */
export interface ApiErrorBody {
  error: {
    code: string;
    message: string;
    fields?: Record<string, string>;
    requestId?: string;
  };
}
