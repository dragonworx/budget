import 'package:budget_client/data/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('normalizeStreamName title case', () {
    test('trims, collapses spaces, and title-cases each word', () {
      expect(normalizeStreamName('holiday fund'), 'Holiday Fund');
      expect(normalizeStreamName('  holiday fund '), 'Holiday Fund');
      expect(normalizeStreamName('  Big   shop '), 'Big Shop');
    });

    test('leaves a word untouched when it already has an uppercase letter', () {
      expect(normalizeStreamName('eBay savings'), 'eBay Savings');
      expect(normalizeStreamName('AGL'), 'AGL');
      expect(normalizeStreamName('iCloud'), 'iCloud');
    });

    test('never lowercases', () {
      expect(normalizeStreamName('Holiday fund'), 'Holiday Fund');
      expect(normalizeStreamName('holiday FUND'), 'Holiday FUND');
      expect(normalizeStreamName('RENT'), 'RENT');
    });

    test('blank after trim is empty', () {
      expect(normalizeStreamName('   '), '');
      expect(normalizeStreamName(''), '');
    });
  });
}
