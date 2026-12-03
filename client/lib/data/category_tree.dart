import 'models.dart';

/// True when [name] is the reserved Sync category (never nested).
bool isSyncCategoryName(String name) =>
    normalizeCategoryName(name).toLowerCase() == 'sync';

/// Sibling order: [Category.sortOrder], then natural name, then id.
int compareCategorySiblings(Category a, Category b) {
  final o = a.sortOrder.compareTo(b.sortOrder);
  if (o != 0) return o;
  final n = compareCategoryNames(a.name, b.name);
  if (n != 0) return n;
  return a.id.compareTo(b.id);
}

List<Category> siblingSorted(Iterable<Category> list) =>
    [...list]..sort(compareCategorySiblings);

/// Top-level categories of [all], in sibling order.
List<Category> rootCategories(Iterable<Category> all) =>
    siblingSorted(all.where((c) => c.parentId == null));

/// Direct children of [parentId] in sibling order.
List<Category> childCategories(Iterable<Category> all, String parentId) =>
    siblingSorted(all.where((c) => c.parentId == parentId));

Category? categoryById(Iterable<Category> all, String? id) {
  if (id == null) return null;
  for (final c in all) {
    if (c.id == id) return c;
  }
  return null;
}

/// Ancestors from the root down to [id], including [id].
List<Category> categoryPath(Iterable<Category> all, String id) {
  final byId = {for (final c in all) c.id: c};
  final c = byId[id];
  if (c == null) return const [];
  final chain = <Category>[c];
  var p = c.parentId;
  final seen = <String>{c.id};
  while (p != null && seen.add(p)) {
    final parent = byId[p];
    if (parent == null) break;
    chain.insert(0, parent);
    p = parent.parentId;
  }
  return chain;
}

/// "Utilities › Power".
String categoryPathLabel(
  Iterable<Category> all,
  String id, {
  String sep = ' › ',
}) => categoryPath(all, id).map((c) => c.name).join(sep);

/// Hidden itself, or a hidden ancestor (a hidden parent hides the branch
/// in transaction pickers).
bool hiddenInPicker(Iterable<Category> all, Category c) {
  if (c.hidden) return true;
  for (final step in categoryPath(all, c.id)) {
    if (step.hidden) return true;
  }
  return false;
}

/// True when [c] is the reserved system Sync category.
bool isSyncCategory(Category c) => isSyncCategoryName(c.name);

/// Categories the user may pick, manage, filter, or chart. The reserved
/// Sync category is an architecture hook for sync transactions, not a
/// label the user chooses, so it is omitted everywhere.
List<Category> userVisibleCategories(Iterable<Category> all) => [
  for (final c in all)
    if (!isSyncCategory(c)) c,
];

/// Categories that may be chosen for a new event (hidden branches and
/// the reserved Sync category out).
List<Category> visibleForPicker(Iterable<Category> all) => [
  for (final c in userVisibleCategories(all))
    if (!hiddenInPicker(all, c)) c,
];

/// True when [c] has no children (a leaf: the only kind that can hold
/// transactions or be favourited).
bool isCategoryLeaf(Iterable<Category> all, Category c) =>
    all.every((x) => x.parentId != c.id);

bool categoryHasChildren(Iterable<Category> all, String id) =>
    all.any((x) => x.parentId == id);

/// Visible leaves: the only categories a new event may start on or pick.
List<Category> visibleLeaves(Iterable<Category> all) => [
  for (final c in visibleForPicker(all))
    if (isCategoryLeaf(all, c)) c,
];

/// Tree walk: each root, then its children (for the manager list).
List<Category> flattenedTree(Iterable<Category> all) {
  final out = <Category>[];
  void walk(Category c) {
    out.add(c);
    for (final ch in childCategories(all, c.id)) {
      walk(ch);
    }
  }

  for (final r in rootCategories(all)) {
    walk(r);
  }
  return out;
}

/// Whether [child] can be nested under [parent] (max depth 2, no Sync,
/// a parent with children stays top-level, no self).
bool canNestUnder(Iterable<Category> all, Category child, Category parent) {
  if (child.id == parent.id) return false;
  if (parent.parentId != null) return false;
  if (isSyncCategoryName(parent.name) || isSyncCategoryName(child.name)) {
    return false;
  }
  if (childCategories(all, child.id).isNotEmpty) return false;
  return true;
}

/// A category is visible as a "Move to…" parent target.
bool canMoveToParent(Iterable<Category> all, Category child, Category? parent) {
  if (parent == null) {
    return child.parentId != null && !isSyncCategoryName(child.name);
  }
  return canNestUnder(all, child, parent);
}

/// Last time each category was used on a stream: the latest
/// [BudgetEvent.lastUsedAt] of its events. Events with no category or no
/// timestamp are skipped. The transaction date ([BudgetEvent.startDate])
/// is never used, so a future recurring start does not distort order.
Map<String, DateTime> lastUsedAtByCategory(Iterable<BudgetEvent> events) {
  final out = <String, DateTime>{};
  for (final e in events) {
    // Sync is a transaction kind, not a user-facing category, so it
    // must not float to the top of the recents list.
    if (e.isSync) continue;
    final id = e.categoryId;
    final at = e.lastUsedAt;
    if (id == null || id.isEmpty || at == null) continue;
    final prev = out[id];
    if (prev == null || at.isAfter(prev)) out[id] = at;
  }
  return out;
}

/// A leaf's last-used time, or a folder's most recently used descendant.
DateTime? effectiveLastUsed(
  Iterable<Category> all,
  Category c,
  Map<String, DateTime> lastUsed,
) {
  if (isCategoryLeaf(all, c)) return lastUsed[c.id];
  DateTime? best;
  for (final ch in all.where((x) => x.parentId == c.id)) {
    final t = effectiveLastUsed(all, ch, lastUsed);
    if (t != null && (best == null || t.isAfter(best))) best = t;
  }
  return best;
}

/// Picker sibling order: most recently used first; unused keep
/// [compareCategorySiblings] (manual [Category.sortOrder], then name, id).
/// When [lastUsed] is null, this is the same as [compareCategorySiblings].
int comparePickerSiblings(
  Category a,
  Category b, {
  required Iterable<Category> all,
  Map<String, DateTime>? lastUsed,
}) {
  if (lastUsed != null) {
    final ta = effectiveLastUsed(all, a, lastUsed);
    final tb = effectiveLastUsed(all, b, lastUsed);
    if (ta != null && tb != null) {
      final c = tb.compareTo(ta);
      if (c != 0) return c;
    } else if (ta != null) {
      return -1;
    } else if (tb != null) {
      return 1;
    }
  }
  return compareCategorySiblings(a, b);
}

List<Category> pickerSiblings(
  Iterable<Category> all,
  String? parentId, {
  Map<String, DateTime>? lastUsed,
}) {
  final list = [
    for (final c in userVisibleCategories(all))
      if (c.parentId == parentId) c,
  ];
  list.sort(
    (a, b) => comparePickerSiblings(a, b, all: all, lastUsed: lastUsed),
  );
  return list;
}

/// Top-level picker rows, optionally last-used first.
List<Category> pickerRootCategories(
  Iterable<Category> all, {
  Map<String, DateTime>? lastUsed,
}) => pickerSiblings(all, null, lastUsed: lastUsed);

/// Direct children in the picker, optionally last-used first.
List<Category> pickerChildCategories(
  Iterable<Category> all,
  String parentId, {
  Map<String, DateTime>? lastUsed,
}) => pickerSiblings(all, parentId, lastUsed: lastUsed);

/// How often a category has been assigned by the current user.
class CategoryUse {
  const CategoryUse({this.count = 0, this.lastUsedAt});
  final int count;
  final DateTime? lastUsedAt;
}

/// A visible leaf plus its usage, as returned by the category-usage API.
class CategoryUsageEntry {
  const CategoryUsageEntry({
    required this.category,
    this.useCount = 0,
    this.lastUsedAt,
  });

  final Category category;
  final int useCount;
  final DateTime? lastUsedAt;

  factory CategoryUsageEntry.fromJson(Map<String, dynamic> j) =>
      CategoryUsageEntry(
        category: Category.fromJson(j),
        useCount: (j['useCount'] as num?)?.toInt() ?? 0,
        lastUsedAt: j['lastUsedAt'] == null
            ? null
            : DateTime.tryParse(j['lastUsedAt'] as String)?.toUtc(),
      );
}

/// Flattened assignable categories: most used first, unused alphabetically.
List<Category> categoriesByUsage(
  Iterable<Category> all, {
  Map<String, CategoryUse> usage = const {},
}) {
  final leaves = visibleLeaves(all);
  int cmp(Category a, Category b) {
    final ua = usage[a.id];
    final ub = usage[b.id];
    final ca = ua?.count ?? 0;
    final cb = ub?.count ?? 0;
    if (ca != cb) return cb.compareTo(ca);
    if (ca > 0) {
      final ta = ua?.lastUsedAt;
      final tb = ub?.lastUsedAt;
      if (ta != null && tb != null) {
        final t = tb.compareTo(ta);
        if (t != 0) return t;
      } else if (ta != null) {
        return -1;
      } else if (tb != null) {
        return 1;
      }
    }
    final n = compareCategoryNames(a.name, b.name);
    if (n != 0) return n;
    return a.id.compareTo(b.id);
  }

  return [...leaves]..sort(cmp);
}
