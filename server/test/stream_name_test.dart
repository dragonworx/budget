import 'package:budget_server/domain/title_case.dart';
import 'package:test/test.dart';

import 'authz/harness.dart';

void main() {
  group('titleCaseTrimmedName', () {
    test('trims, collapses spaces, and title-cases each word', () {
      expect(titleCaseTrimmedName('holiday fund'), 'Holiday Fund');
      expect(titleCaseTrimmedName('  holiday fund '), 'Holiday Fund');
      expect(titleCaseTrimmedName('  Big   shop '), 'Big Shop');
    });

    test('leaves a word untouched when it already has an uppercase letter', () {
      expect(titleCaseTrimmedName('eBay savings'), 'eBay Savings');
      expect(titleCaseTrimmedName('AGL'), 'AGL');
      expect(titleCaseTrimmedName('iCloud'), 'iCloud');
    });

    test('never lowercases', () {
      expect(titleCaseTrimmedName('Holiday fund'), 'Holiday Fund');
      expect(titleCaseTrimmedName('holiday FUND'), 'Holiday FUND');
      expect(titleCaseTrimmedName('RENT'), 'RENT');
    });
  });

  final h = Harness('streamname.authtest.example');
  setUpAll(() => h.open());
  tearDownAll(() => h.close());

  test('POST /api/streams title-cases the name', () async {
    if (!h.ok) return markTestSkipped('no test DB');
    final tag = DateTime.now().microsecondsSinceEpoch.toString();
    final r = await h.call('POST', '/api/streams', as: 'own', body: {
      'name': '  holiday fund $tag ',
      'seedDate': '2026-01-01',
      'seedBalance': '0',
    });
    expect(r.status, 201, reason: '${r.json}');
    expect(r.json['name'], 'Holiday Fund $tag');
  });

  test('PATCH /api/streams/:id title-cases a renamed stream', () async {
    if (!h.ok) return markTestSkipped('no test DB');
    final tag = DateTime.now().microsecondsSinceEpoch.toString();
    final created = await h.call('POST', '/api/streams', as: 'own', body: {
      'name': 'QA Title Case $tag',
      'seedDate': '2026-01-01',
      'seedBalance': '0',
    });
    expect(created.status, 201, reason: '${created.json}');
    expect(created.json['name'], 'QA Title Case $tag');

    final id = created.json['id'] as String;
    final patched = await h.call('PATCH', '/api/streams/$id', as: 'own', body: {
      'name': '  holiday   FUND $tag ',
    });
    expect(patched.status, 200, reason: '${patched.json}');
    expect(patched.json['name'], 'Holiday FUND $tag');
  });

  test('PATCH without a name leaves an existing mixed-case name alone',
      () async {
    if (!h.ok) return markTestSkipped('no test DB');
    final tag = DateTime.now().microsecondsSinceEpoch.toString();
    final created = await h.call('POST', '/api/streams', as: 'own', body: {
      // Words with an existing capital stay; "eBay" is preserved.
      'name': 'eBay stash $tag',
      'seedDate': '2026-01-01',
      'seedBalance': '0',
    });
    expect(created.status, 201, reason: '${created.json}');
    expect(created.json['name'], 'eBay Stash $tag');

    final id = created.json['id'] as String;
    final patched = await h.call('PATCH', '/api/streams/$id', as: 'own', body: {
      'seedBalance': '10',
    });
    expect(patched.status, 200, reason: '${patched.json}');
    expect(patched.json['name'], 'eBay Stash $tag');
    expect(patched.json['seedBalance'], '10');
  });
}
