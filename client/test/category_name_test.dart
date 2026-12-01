import 'package:budget_client/data/models.dart';
import 'package:flutter_test/flutter_test.dart';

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

    test('duplicate checks use the normalised name', () {
      final list = [
        const Category(
          id: 'a',
          streamId: 's',
          name: 'Car Insurance',
          color: '#3D6FD8',
        ),
      ];
      expect(categoryNameProblem('car insurance', list), isNotNull);
      expect(categoryNameProblem('  CAR   insurance ', list), isNotNull);
      expect(categoryNameProblem('Fuel', list), isNull);
    });

    test('Sync is reserved as a transaction type, not a category name', () {
      expect(
        categoryNameProblem('Sync', const []),
        'Sync is a transaction type, not a category',
      );
      expect(categoryNameProblem(' sync ', const []), isNotNull);
      expect(categoryNameProblem('SYNC', const []), isNotNull);
      expect(categoryNameProblem('Syncing', const []), isNull);
    });
  });
}
