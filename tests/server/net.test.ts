import { describe, expect, test } from 'bun:test';
import { ConfigError, loadConfig } from '../../src/server/config.ts';
import { clientIp } from '../../src/server/http.ts';
import { addressBytes, addressMatcher, parseAddressRange } from '../../src/server/net.ts';

const hex = (b: Uint8Array | null) => (b ? Buffer.from(b).toString('hex') : null);

describe('addressBytes', () => {
  test('IPv4 is stored IPv6-mapped', () => {
    expect(hex(addressBytes('127.0.0.1'))).toBe('00000000000000000000ffff7f000001');
    expect(hex(addressBytes('::ffff:127.0.0.1'))).toBe('00000000000000000000ffff7f000001');
    expect(hex(addressBytes('::ffff:7f00:1'))).toBe('00000000000000000000ffff7f000001');
  });

  test('IPv6 forms', () => {
    expect(hex(addressBytes('::'))).toBe('0'.repeat(32));
    expect(hex(addressBytes('::1'))).toBe(`${'0'.repeat(31)}1`);
    expect(hex(addressBytes('2001:db8::8a2e:370:7334'))).toBe('20010db80000000000008a2e03707334');
    expect(hex(addressBytes('2001:DB8:0:0:0:0:0:1'))).toBe('20010db8000000000000000000000001');
    expect(hex(addressBytes('[fe80::1%eth0]'))).toBe('fe800000000000000000000000000001');
  });

  test('rejects what is not an address', () => {
    for (const bad of ['', 'localhost', '1.2.3', '1.2.3.4.5', '256.1.1.1', '01234.1.1.1', '1::2::3', ':::', '1:2:3:4:5:6:7:8:9', '12345::', 'g::1', '::ffff:1.2.3', '1.2.3.4:80']) {
      expect(addressBytes(bad)).toBeNull();
    }
  });
});

describe('trusted proxy rules', () => {
  test('parses addresses and ranges', () => {
    expect(parseAddressRange('10.0.0.0/8')?.bits).toBe(104);
    expect(parseAddressRange('10.1.2.3')?.bits).toBe(128);
    expect(parseAddressRange('fd00::/8')?.bits).toBe(8);
    for (const bad of ['10.0.0.0/33', '::/129', '10.0.0.0/', '10.0.0.0/8/1', '10.0.0.0/x', 'example.com']) {
      expect(parseAddressRange(bad)).toBeNull();
    }
  });

  test('matches ranges of either family, and IPv4 in its mapped form', () => {
    const trusted = addressMatcher(['127.0.0.1', '::1', '172.16.0.0/12', 'fd00::/8']);
    expect(trusted('127.0.0.1')).toBe(true);
    expect(trusted('::ffff:127.0.0.1')).toBe(true);
    expect(trusted('::1')).toBe(true);
    expect(trusted('172.18.0.1')).toBe(true);
    expect(trusted('::ffff:172.31.255.254')).toBe(true);
    expect(trusted('172.32.0.1')).toBe(false);
    expect(trusted('172.15.255.255')).toBe(false);
    expect(trusted('fd12:3456::1')).toBe(true);
    expect(trusted('fe80::1')).toBe(false);
    expect(trusted('203.0.113.9')).toBe(false);
    expect(trusted('unknown')).toBe(false);
    expect(addressMatcher([])('127.0.0.1')).toBe(false);
    expect(() => addressMatcher(['nope'])).toThrow('Not an IP address or CIDR range: nope');
  });
});

describe('clientIp', () => {
  const trusted = addressMatcher(['127.0.0.1', '172.16.0.0/12']);
  const req = (xff?: string) => new Request('http://app/', xff ? { headers: { 'x-forwarded-for': xff } } : {});

  test('believes X-Forwarded-For only from a trusted peer', () => {
    expect(clientIp(req('198.51.100.7'), '172.18.0.1', trusted)).toBe('198.51.100.7');
    expect(clientIp(req('198.51.100.7'), '203.0.113.9', trusted)).toBe('203.0.113.9');
    expect(clientIp(req(), '172.18.0.1', trusted)).toBe('172.18.0.1');
    expect(clientIp(req(), null, trusted)).toBe('unknown');
  });

  test('takes the nearest hop that is not one of ours, so a forged left-hand entry is ignored', () => {
    expect(clientIp(req('6.6.6.6, 198.51.100.7, 172.20.0.5'), '127.0.0.1', trusted)).toBe('198.51.100.7');
    expect(clientIp(req('172.20.0.5, 127.0.0.1'), '127.0.0.1', trusted)).toBe('127.0.0.1');
  });
});

describe('TRUSTED_PROXIES setting', () => {
  test('defaults to loopback in production and nothing in development', () => {
    const prod = loadConfig({
      APP_ENV: 'production',
      GOOGLE_CLIENT_ID: 'client.apps.googleusercontent.com',
      SESSION_SECRET: 'x'.repeat(32),
      PUBLIC_ORIGIN: 'https://budgie.example',
      ADMIN_EMAILS: 'admin@example.com',
      BUDGIE_DATABASE_URL: 'postgres://u:p@db:5432/budgie',
      POWERSYNC_URL: 'http://powersync:8080',
    });
    expect(prod.trustedProxies).toEqual(['127.0.0.1', '::1']);
    expect(loadConfig({ APP_ENV: 'development' }).trustedProxies).toEqual([]);
  });

  test('accepts ranges and refuses anything else at startup', () => {
    expect(loadConfig({ APP_ENV: 'development', TRUSTED_PROXIES: '127.0.0.1, 172.16.0.0/12,fd00::/8' }).trustedProxies).toEqual([
      '127.0.0.1',
      '172.16.0.0/12',
      'fd00::/8',
    ]);
    expect(() => loadConfig({ APP_ENV: 'development', TRUSTED_PROXIES: '127.0.0.1,proxy.local,10.0.0.0/40' })).toThrow(
      new ConfigError('TRUSTED_PROXIES must list IP addresses or CIDR ranges; not understood: proxy.local, 10.0.0.0/40'),
    );
  });
});
