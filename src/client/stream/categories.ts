/** Category tree helpers. */
import type { CategoryDTO } from '../../shared/types.ts';

export interface CategoryInfo {
  cat: CategoryDTO;
  parent: CategoryDTO | null;
  /** "Parent › Child" or "Name". */
  path: string;
  leaf: boolean;
}

export function categoryIndex(categories: readonly CategoryDTO[]): Map<string, CategoryInfo> {
  const byId = new Map(categories.map((c) => [c.id, c]));
  const hasChildren = new Set(categories.filter((c) => c.parentId).map((c) => c.parentId!));
  const out = new Map<string, CategoryInfo>();
  for (const c of categories) {
    const parent = c.parentId ? (byId.get(c.parentId) ?? null) : null;
    out.set(c.id, { cat: c, parent, path: parent ? `${parent.name} › ${c.name}` : c.name, leaf: !hasChildren.has(c.id) });
  }
  return out;
}

/** Top-level categories in order, each followed by its children. */
export function orderedTree(categories: readonly CategoryDTO[]): { cat: CategoryDTO; depth: 0 | 1 }[] {
  const tops = categories.filter((c) => !c.parentId).sort((a, b) => a.position - b.position || a.name.localeCompare(b.name));
  const out: { cat: CategoryDTO; depth: 0 | 1 }[] = [];
  for (const t of tops) {
    out.push({ cat: t, depth: 0 });
    for (const c of categories.filter((x) => x.parentId === t.id).sort((a, b) => a.position - b.position || a.name.localeCompare(b.name))) {
      out.push({ cat: c, depth: 1 });
    }
  }
  return out;
}

/** Categories a transaction can sit on (no sub-categories, not Sync). */
export function leafChoices(categories: readonly CategoryDTO[], includeHidden = false): CategoryInfo[] {
  const idx = categoryIndex(categories);
  return orderedTree(categories)
    .map(({ cat }) => idx.get(cat.id)!)
    .filter((i) => i.leaf && !i.cat.system && (includeHidden || !i.cat.hidden));
}
