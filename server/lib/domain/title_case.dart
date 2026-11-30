/// Title-case a name that is already trimmed and single-spaced.
///
/// Uppercases the first letter of each space-separated word, and the
/// letter after '-' or '/'. A word that already contains an uppercase
/// letter (AGL, eBay, iCloud) is left untouched. Never lowercases.
String titleCaseName(String name) {
  if (name.isEmpty) return name;
  return name.split(' ').map(_titleCaseWord).join(' ');
}

/// Trim, collapse inner runs of spaces, then [titleCaseName].
String titleCaseTrimmedName(String raw) =>
    titleCaseName(raw.trim().replaceAll(RegExp(r'\s+'), ' '));

String _titleCaseWord(String word) {
  if (word.isEmpty) return word;
  for (final r in word.runes) {
    final c = String.fromCharCode(r);
    if (c != c.toLowerCase()) return word;
  }
  final buf = StringBuffer();
  var cap = true;
  for (final r in word.runes) {
    final c = String.fromCharCode(r);
    if (cap && c != c.toUpperCase()) {
      buf.write(c.toUpperCase());
      cap = false;
    } else {
      buf.write(c);
      cap = c == '-' || c == '/';
    }
  }
  return buf.toString();
}
