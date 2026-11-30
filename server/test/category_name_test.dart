import 'package:test/test.dart';

import 'package:budget_server/repo/category_repo.dart';

void main() {
  group('normalizeCategoryName title case', () {
    test('trims, collapses spaces, and title-cases each word', () {
      expect(normalizeCategoryName('  car insurance '), 'Car Insurance');
      expect(normalizeCategoryName('groceries'), 'Groceries');
      expect(normalizeCategoryName('  Big   shop '), 'Big Shop');
    });

    test('capitalises after - and /', () {
      expect(normalizeCategoryName('pet/vet'), 'Pet/Vet');
      expect(normalizeCategoryName('car-insurance'), 'Car-Insurance');
      expect(normalizeCategoryName('pet / vet'), 'Pet / Vet');
    });

    test('leaves a word untouched when it already has an uppercase letter', () {
      expect(normalizeCategoryName('AGL'), 'AGL');
      expect(normalizeCategoryName('eBay'), 'eBay');
      expect(normalizeCategoryName('iCloud'), 'iCloud');
      expect(normalizeCategoryName('eBay store'), 'eBay Store');
      expect(normalizeCategoryName('AGL bills'), 'AGL Bills');
      expect(normalizeCategoryName('iCloud-backup'), 'iCloud-backup');
    });

    test('never lowercases', () {
      expect(normalizeCategoryName('RENT'), 'RENT');
      expect(normalizeCategoryName('Holiday fund'), 'Holiday Fund');
      expect(normalizeCategoryName('holiday FUND'), 'Holiday FUND');
    });

    test('blank or missing names are rejected', () {
      expect(() => normalizeCategoryName('   '),
          throwsA(isA<CategoryNameException>()));
      expect(() => normalizeCategoryName(null),
          throwsA(isA<CategoryNameException>()));
    });
  });
}
