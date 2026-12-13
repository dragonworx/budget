/**
 * IP addresses and ranges, for deciding which proxies' X-Forwarded-For to trust.
 *
 * Every address is compared as 16 bytes, with IPv4 written as IPv6-mapped
 * (::ffff:a.b.c.d), so `127.0.0.1` also matches the `::ffff:127.0.0.1` that
 * dual-stack sockets report. A rule is an address or a CIDR range of either
 * family: `127.0.0.1`, `::1`, `172.16.0.0/12`, `fd00::/8`.
 */

export interface AddressRange {
  /** The range's first address, as 16 bytes. */
  readonly base: Uint8Array;
  /** How many leading bits must match (0..128). */
  readonly bits: number;
}

function ipv4(text: string): number[] | null {
  const parts = text.split('.');
  if (parts.length !== 4) return null;
  const bytes: number[] = [];
  for (const part of parts) {
    if (!/^\d{1,3}$/.test(part)) return null;
    const n = Number(part);
    if (n > 255) return null;
    bytes.push(n);
  }
  return bytes;
}

function ipv6(text: string): Uint8Array | null {
  let s = text;
  // An IPv4 tail (::ffff:1.2.3.4) becomes two hex groups.
  const lastColon = s.lastIndexOf(':');
  if (lastColon >= 0 && s.includes('.', lastColon)) {
    const tail = ipv4(s.slice(lastColon + 1));
    if (!tail) return null;
    s = `${s.slice(0, lastColon + 1)}${((tail[0]! << 8) | tail[1]!).toString(16)}:${((tail[2]! << 8) | tail[3]!).toString(16)}`;
  }
  const halves = s.split('::');
  if (halves.length > 2) return null;
  const groupsOf = (h: string): string[] => (h === '' ? [] : h.split(':'));
  const head = groupsOf(halves[0]!);
  const tail = halves.length === 2 ? groupsOf(halves[1]!) : [];
  const missing = 8 - head.length - tail.length;
  if (halves.length === 2 ? missing < 1 : missing !== 0) return null;
  const groups = [...head, ...new Array<string>(halves.length === 2 ? missing : 0).fill('0'), ...tail];
  const out = new Uint8Array(16);
  for (let i = 0; i < 8; i++) {
    const g = groups[i]!;
    if (!/^[0-9a-f]{1,4}$/i.test(g)) return null;
    const n = parseInt(g, 16);
    out[i * 2] = n >> 8;
    out[i * 2 + 1] = n & 0xff;
  }
  return out;
}

/** An address as 16 bytes (IPv4 as IPv6-mapped), or null if `text` is not an address. */
export function addressBytes(text: string): Uint8Array | null {
  let s = text.trim();
  if (s.startsWith('[') && s.endsWith(']')) s = s.slice(1, -1);
  const zone = s.indexOf('%');
  if (zone >= 0) s = s.slice(0, zone);
  const v4 = ipv4(s);
  if (v4) return Uint8Array.from([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, ...v4]);
  return s.includes(':') ? ipv6(s) : null;
}

/** Parses `address` or `address/prefix`; null if it is neither. */
export function parseAddressRange(rule: string): AddressRange | null {
  const [address, prefix, extra] = rule.trim().split('/');
  if (address === undefined || extra !== undefined) return null;
  const base = addressBytes(address);
  if (!base) return null;
  const isV4 = ipv4(address.trim()) !== null;
  const max = isV4 ? 32 : 128;
  let bits = max;
  if (prefix !== undefined) {
    if (!/^\d{1,3}$/.test(prefix)) return null;
    bits = Number(prefix);
    if (bits > max) return null;
  }
  return { base, bits: isV4 ? bits + 96 : bits };
}

function inRange(address: Uint8Array, range: AddressRange): boolean {
  let bits = range.bits;
  for (let i = 0; i < 16 && bits > 0; i++, bits -= 8) {
    const mask = bits >= 8 ? 0xff : (0xff << (8 - bits)) & 0xff;
    if ((address[i]! & mask) !== (range.base[i]! & mask)) return false;
  }
  return true;
}

/**
 * A test for "is this address one of `rules`". Throws on a rule that is not an
 * address or range (configuration is checked at startup, so this never happens
 * per request).
 */
export function addressMatcher(rules: readonly string[]): (address: string) => boolean {
  const ranges = rules.map((rule) => {
    const range = parseAddressRange(rule);
    if (!range) throw new Error(`Not an IP address or CIDR range: ${rule}`);
    return range;
  });
  if (ranges.length === 0) return () => false;
  return (address) => {
    const bytes = addressBytes(address);
    return bytes !== null && ranges.some((r) => inRange(bytes, r));
  };
}
