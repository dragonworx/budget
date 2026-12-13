/** A stream's categories: add, rename, recolour, nest, hide, reorder, delete. */
import { useState } from 'react';
import { leastUsedColor } from '../../shared/palette.ts';
import type { CategoryDTO, Role } from '../../shared/types.ts';
import { roleAtLeast } from '../../shared/types.ts';
import { useSession } from '../app/hooks.ts';
import { useAction } from '../lib/action.ts';
import { notify } from '../lib/notices.ts';
import { type CategoryUsage, categoryUsage, createCategory, deleteCategory, reorderCategories, setCategoryHidden, updateCategory } from '../sync/writes.ts';
import { Button, IconButton } from '../ui/Button.tsx';
import { ColorPicker, Field, Select, TextInput } from '../ui/fields.tsx';
import { Menu, MenuItem, MenuSeparator } from '../ui/Menu.tsx';
import { Callout } from '../ui/misc.tsx';
import { Sheet } from '../ui/Sheet.tsx';
import { leafChoices, orderedTree } from './categories.ts';

type Editing = { kind: 'new'; parentId: string | null } | { kind: 'edit'; cat: CategoryDTO } | { kind: 'delete'; cat: CategoryDTO; usage: CategoryUsage };

export function CategoriesManager({ categories, role, onClose }: { categories: CategoryDTO[]; role: Role; onClose: () => void }) {
  const { db } = useSession();
  const [editing, setEditing] = useState<Editing | null>(null);
  const canEdit = roleAtLeast(role, 'editor');
  const tree = orderedTree(categories);
  const streamId = categories[0]?.streamId ?? '';

  const move = useAction(async (cat: CategoryDTO, dir: -1 | 1) => {
    const siblings = tree.filter((t) => t.cat.parentId === cat.parentId && !t.cat.system).map((t) => t.cat);
    const i = siblings.findIndex((c) => c.id === cat.id);
    const j = i + dir;
    if (i < 0 || j < 0 || j >= siblings.length) return;
    const ids = siblings.map((c) => c.id);
    [ids[i], ids[j]] = [ids[j]!, ids[i]!];
    await reorderCategories(db, ids);
  });

  const askDelete = useAction(async (cat: CategoryDTO) => {
    const usage = await categoryUsage(db, cat.id);
    setEditing({ kind: 'delete', cat, usage });
  });

  return (
    <Sheet
      open
      onClose={onClose}
      title="Categories"
      width={560}
      actions={
        canEdit ? (
          <Button variant="primary" size="sm" icon="plus" onClick={() => setEditing({ kind: 'new', parentId: null })}>
            Add
          </Button>
        ) : undefined
      }
    >
      <div className="stack">
        <p className="muted" style={{ fontSize: 14 }}>
          Group categories two levels deep. Transactions go on categories without sub-categories. Hidden categories don't count towards the balance.
        </p>
        <div className="list">
          {tree.map(({ cat, depth }) => {
            const siblings = tree.filter((t) => t.cat.parentId === cat.parentId && !t.cat.system);
            const pos = siblings.findIndex((t) => t.cat.id === cat.id);
            return (
              <div key={cat.id} className={['cat-row', depth === 1 && 'child', cat.hidden && 'hidden-cat'].filter(Boolean).join(' ')}>
                <span className="swatch" style={{ background: cat.color }} />
                <span className="grow ellipsis name" style={{ fontWeight: depth === 0 ? 650 : 500 }}>
                  {cat.name}
                </span>
                {cat.system && <span className="badge">Balance syncs</span>}
                {cat.hidden && <span className="badge">Hidden</span>}
                {canEdit && (
                  <Menu
                    label={`${cat.name} actions`}
                    trigger={(p) => <IconButton {...p} icon="more" label={`${cat.name} actions`} size="sm" />}
                  >
                    <MenuItem icon="edit" onSelect={() => setEditing({ kind: 'edit', cat })}>
                      {cat.system ? 'Change colour' : 'Edit'}
                    </MenuItem>
                    {!cat.system && depth === 0 && (
                      <MenuItem icon="plus" onSelect={() => setEditing({ kind: 'new', parentId: cat.id })}>
                        Add sub-category
                      </MenuItem>
                    )}
                    {!cat.system && (
                      <MenuItem icon={cat.hidden ? 'eye' : 'eyeOff'} onSelect={() => void setCategoryHidden(db, cat.id, !cat.hidden)}>
                        {cat.hidden ? 'Show' : 'Hide'}
                      </MenuItem>
                    )}
                    {!cat.system && pos > 0 && (
                      <MenuItem icon="chevronUp" onSelect={() => void move.run(cat, -1)}>
                        Move up
                      </MenuItem>
                    )}
                    {!cat.system && pos >= 0 && pos < siblings.length - 1 && (
                      <MenuItem icon="chevronDown" onSelect={() => void move.run(cat, 1)}>
                        Move down
                      </MenuItem>
                    )}
                    {!cat.system && (
                      <>
                        <MenuSeparator />
                        <MenuItem icon="trash" danger onSelect={() => void askDelete.run(cat)}>
                          Delete…
                        </MenuItem>
                      </>
                    )}
                  </Menu>
                )}
              </div>
            );
          })}
        </div>
      </div>
      {editing?.kind === 'new' && (
        <CategoryForm streamId={streamId} categories={categories} parentId={editing.parentId} cat={null} onClose={() => setEditing(null)} />
      )}
      {editing?.kind === 'edit' && (
        <CategoryForm streamId={streamId} categories={categories} parentId={editing.cat.parentId} cat={editing.cat} onClose={() => setEditing(null)} />
      )}
      {editing?.kind === 'delete' && <DeleteCategory cat={editing.cat} usage={editing.usage} categories={categories} onClose={() => setEditing(null)} />}
    </Sheet>
  );
}

function CategoryForm({
  streamId,
  categories,
  parentId: initialParent,
  cat,
  onClose,
}: {
  streamId: string;
  categories: CategoryDTO[];
  parentId: string | null;
  cat: CategoryDTO | null;
  onClose: () => void;
}) {
  const { db } = useSession();
  const [name, setName] = useState(cat?.name ?? '');
  const [color, setColor] = useState(cat?.color ?? leastUsedColor(categories.map((c) => c.color)));
  const [parentId, setParentId] = useState<string>(initialParent ?? '');
  const hasChildren = cat ? categories.some((c) => c.parentId === cat.id) : false;
  const parents = categories.filter((c) => !c.parentId && !c.system && c.id !== cat?.id);

  const save = useAction(async () => {
    const input = { name, color, parentId: parentId || null, hidden: cat?.hidden ?? false };
    if (cat) await updateCategory(db, cat.id, input);
    else {
      const r = await createCategory(db, streamId, input);
      if (r.moved > 0) {
        const parent = categories.find((c) => c.id === input.parentId);
        notify({ kind: 'info', message: `${r.moved} transaction${r.moved === 1 ? '' : 's'} moved from ${parent?.name ?? 'the parent'} into ${name.trim()}` });
      }
    }
    return true;
  });

  const parentHasTransactionsNote = !cat && parentId ? 'Transactions on the parent move into the new sub-category.' : undefined;

  return (
    <Sheet
      open
      onClose={onClose}
      title={cat ? (cat.system ? 'Sync category' : 'Edit category') : parentId ? 'New sub-category' : 'New category'}
      width={460}
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" busy={save.busy} onClick={() => void save.run().then((ok) => ok && onClose())}>
            Save
          </Button>
        </>
      }
    >
      <form
        className="stack loose"
        onSubmit={(e) => {
          e.preventDefault();
          void save.run().then((ok) => ok && onClose());
        }}
      >
        {!cat?.system && (
          <Field label="Name" error={save.fields.name}>
            {({ id, invalid }) => <TextInput id={id} value={name} onChange={setName} invalid={invalid} maxLength={40} data-autofocus />}
          </Field>
        )}
        {!cat?.system && !hasChildren && (
          <Field label="Inside" hint={parentHasTransactionsNote} error={save.fields.parent_id}>
            {({ id, invalid, describedBy }) => (
              <Select
                id={id}
                value={parentId}
                onChange={setParentId}
                invalid={invalid}
                describedBy={describedBy}
                options={[{ value: '', label: 'Nothing (top level)' }, ...parents.map((p) => ({ value: p.id, label: p.name }))]}
              />
            )}
          </Field>
        )}
        <Field label="Colour" error={save.fields.color}>
          {() => <ColorPicker value={color} onChange={setColor} />}
        </Field>
        {save.error && <Callout tone="danger">{save.error}</Callout>}
        <button type="submit" hidden />
      </form>
    </Sheet>
  );
}

function DeleteCategory({ cat, usage, categories, onClose }: { cat: CategoryDTO; usage: CategoryUsage; categories: CategoryDTO[]; onClose: () => void }) {
  const { db } = useSession();
  // Where its transactions can go, in the tree's order; a sibling first, if it has one.
  const targets = leafChoices(categories, true).filter((t) => !usage.categoryIds.includes(t.cat.id));
  const sibling = cat.parentId ? targets.find((t) => t.cat.parentId === cat.parentId) : undefined;
  const [moveTo, setMoveTo] = useState<string>((sibling ?? targets[0])?.cat.id ?? '');
  const [mode, setMode] = useState<'move' | 'delete'>(usage.transactions > 0 && targets.length > 0 ? 'move' : 'delete');
  const del = useAction(async () => {
    await deleteCategory(db, cat.id, usage.transactions > 0 && mode === 'move' ? moveTo : null);
    return true;
  }, { success: `${cat.name} was deleted` });
  const subs = usage.categoryIds.length - 1;
  return (
    <Sheet
      open
      onClose={onClose}
      title={`Delete ${cat.name}?`}
      width={480}
      footer={
        <>
          <Button onClick={onClose} data-autofocus>
            Cancel
          </Button>
          <Button variant="danger" busy={del.busy} onClick={() => void del.run().then((ok) => ok && onClose())}>
            Delete
          </Button>
        </>
      }
    >
      <div className="stack loose">
        <p className="muted">
          {subs > 0 && `Its ${subs} sub-categor${subs === 1 ? 'y goes' : 'ies go'} with it. `}
          {usage.transactions === 0
            ? 'It has no transactions.'
            : `It has ${usage.transactions} transaction${usage.transactions === 1 ? '' : 's'}${usage.transfers > 0 ? `, including ${usage.transfers} transfer${usage.transfers === 1 ? '' : 's'}` : ''}.`}
        </p>
        {usage.transactions > 0 && (
          <div className="stack">
            <label className="radio-row">
              <input type="radio" name="del-mode" checked={mode === 'move'} disabled={targets.length === 0} onChange={() => setMode('move')} />
              <span>Move them to another category</span>
            </label>
            {mode === 'move' && targets.length > 0 && (
              <Select value={moveTo} onChange={setMoveTo} options={targets.map((t) => ({ value: t.cat.id, label: t.path }))} />
            )}
            <label className="radio-row">
              <input type="radio" name="del-mode" checked={mode === 'delete'} onChange={() => setMode('delete')} />
              <span>
                Delete them too
                {usage.transfers > 0 && <span className="muted"> (transfers are removed from both streams)</span>}
              </span>
            </label>
          </div>
        )}
        {mode === 'delete' && usage.transactions > 0 && (
          <Callout tone="warning">
            {usage.transactions} transaction{usage.transactions === 1 ? '' : 's'} will be deleted. This can’t be undone.
          </Callout>
        )}
        {del.error && <Callout tone="danger">{del.error}</Callout>}
      </div>
    </Sheet>
  );
}
