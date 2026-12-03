import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';
import '../../data/models.dart';
import '../timeline/stack_lanes.dart' show colorFromHex;

/// Solid fill for a category pill so white label text stays readable.
/// Light category colours are darkened until contrast with white is at least 4.5:1.
Color categoryPillFill(Color color) {
  const minContrast = 4.5;
  var fill = color;
  for (var i = 0; i < 16; i++) {
    final contrast = (1.05) / (fill.computeLuminance() + 0.05);
    if (contrast >= minContrast) return fill;
    fill = Color.lerp(fill, const Color(0xFF000000), 0.2)!;
  }
  return fill;
}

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
          final color = categoryPillFill(
            colorFromHex(c.color) ?? AppTheme.accent,
          );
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
                    color: color,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: selected
                          ? Colors.white
                          : Colors.white.withValues(alpha: 0.22),
                      width: selected ? 2 : 1,
                    ),
                  ),
                  child: Text(
                    c.name,
                    maxLines: 1,
                    softWrap: false,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: Colors.white,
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
