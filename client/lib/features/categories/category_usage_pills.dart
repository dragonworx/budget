import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';
import '../../data/models.dart';
import '../timeline/stack_lanes.dart' show colorFromHex;

/// A single horizontally scrolling row of compact category pills.
/// Tapping a pill selects that category; it never saves a transaction.
class CategoryUsagePills extends StatelessWidget {
  const CategoryUsagePills({
    super.key,
    required this.categories,
    required this.selectedId,
    required this.onSelected,
    this.enabled = true,
  });

  final List<Category> categories;
  final String? selectedId;
  final ValueChanged<Category> onSelected;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    if (categories.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return SizedBox(
      key: const ValueKey('editor-category-pills'),
      height: 36,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        primary: false,
        padding: const EdgeInsets.symmetric(vertical: 2),
        itemCount: categories.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, i) {
          final c = categories[i];
          final selected = c.id == selectedId;
          final color = colorFromHex(c.color) ?? AppTheme.accent;
          return Semantics(
            button: enabled,
            selected: selected,
            label: c.name,
            child: Material(
              key: ValueKey('editor-category-pill-${c.id}'),
              color: Colors.transparent,
              child: InkWell(
                onTap: enabled ? () => onSelected(c) : null,
                borderRadius: BorderRadius.circular(999),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: selected ? 0.28 : 0.12),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: color.withValues(alpha: selected ? 1 : 0.45),
                      width: selected ? 2 : 1,
                    ),
                  ),
                  child: Text(
                    c.name,
                    maxLines: 1,
                    softWrap: false,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: color,
                      fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
