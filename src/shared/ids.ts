/**
 * Row identifiers. Most rows have random UUIDs (v4, lowercase); rows with a
 * natural key have ids derived from it, so two devices creating "the same"
 * row offline produce one row, not two:
 *
 *   stream member   <stream_id>:<user_id>
 *   Sync category   <stream_id>:sync
 *   exception       <event_id>:<YYYY-MM-DD>
 *   transfer peer   <stream_id>:<peer_stream_id>
 */

export const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export function isUuid(v: unknown): v is string {
  return typeof v === 'string' && UUID_RE.test(v);
}

/**
 * A random v4 UUID. Built from getRandomValues because crypto.randomUUID is
 * missing on plain-http origins (a phone reaching a dev machine over the LAN).
 */
export function newId(): string {
  const b = new Uint8Array(16);
  crypto.getRandomValues(b);
  b[6] = (b[6]! & 0x0f) | 0x40;
  b[8] = (b[8]! & 0x3f) | 0x80;
  const h = Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

export function memberId(streamId: string, userId: string): string {
  return `${streamId}:${userId}`;
}

export function syncCategoryId(streamId: string): string {
  return `${streamId}:sync`;
}

export function isSyncCategoryId(id: string): boolean {
  return id.endsWith(':sync');
}

export function exceptionId(eventId: string, isoDate: string): string {
  return `${eventId}:${isoDate}`;
}
