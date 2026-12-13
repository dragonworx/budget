/** Create a stream, or change one's settings (with its danger zone). */
import { useState } from 'react';
import { useLocation } from 'wouter';
import { formatDay, isIsoDate, todayLocal } from '../../shared/dates.ts';
import { centsToInput, MAX_BALANCE_CENTS, parseMoney } from '../../shared/money.ts';
import { leastUsedColor } from '../../shared/palette.ts';
import type { Role, StreamDTO } from '../../shared/types.ts';
import { useSession } from '../app/hooks.ts';
import { useAction } from '../lib/action.ts';
import { api } from '../lib/api.ts';
import { notify } from '../lib/notices.ts';
import { createStream, deleteStream, updateStream } from '../sync/writes.ts';
import { Button } from '../ui/Button.tsx';
import { confirm } from '../ui/confirm.tsx';
import { ColorPicker, DateInput, Field, MoneyInput, TextInput } from '../ui/fields.tsx';
import { Callout } from '../ui/misc.tsx';
import { Sheet } from '../ui/Sheet.tsx';

const FIELD_OF: Record<string, string> = { name: 'name', color: 'color', seed_date: 'seedDate', seed_cents: 'seed', alert_cents: 'alert' };

export function StreamForm({
  stream,
  role,
  usedColors,
  onClose,
}: {
  /** null: a new stream. */
  stream: StreamDTO | null;
  role: Role;
  usedColors: string[];
  onClose: () => void;
}) {
  const { db, me } = useSession();
  const [, navigate] = useLocation();
  const [name, setName] = useState(stream?.name ?? '');
  const [color, setColor] = useState(stream?.color ?? leastUsedColor(usedColors));
  const [seed, setSeed] = useState(stream ? centsToInput(stream.seedCents) : '');
  const [seedDate, setSeedDate] = useState(stream?.seedDate ?? formatDay(todayLocal()));
  const [alert, setAlert] = useState(stream && stream.alertCents !== 0 ? centsToInput(stream.alertCents) : '');
  const [local, setLocal] = useState<Record<string, string>>({});
  const owner = role === 'owner';

  const save = useAction(async () => {
    const errs: Record<string, string> = {};
    const s = seed.trim() === '' ? { ok: true as const, cents: 0 } : parseMoney(seed, { allowNegative: true, max: MAX_BALANCE_CENTS });
    const a = alert.trim() === '' ? { ok: true as const, cents: 0 } : parseMoney(alert, { allowNegative: true, max: MAX_BALANCE_CENTS });
    if (!s.ok) errs.seed = s.error;
    if (!a.ok) errs.alert = a.error;
    if (!isIsoDate(seedDate)) errs.seedDate = 'Pick a date';
    setLocal(errs);
    if (!s.ok || !a.ok || Object.keys(errs).length > 0) return null;
    const input = { name, color, seedDate, seedCents: s.cents, alertCents: a.cents };
    if (stream) {
      await updateStream(db, stream.id, input);
      return stream.id;
    }
    return createStream(db, me.user, input);
  });

  const danger = useAction(async (what: 'delete' | 'empty' | 'leave') => {
    if (!stream) return;
    if (what === 'delete') {
      const ok = await confirm({
        title: `Delete ${stream.name}?`,
        message: 'Its transactions, categories and sharing go with it, for everyone it is shared with. Transfers with other streams stay in those streams as ordinary transactions.',
        confirmLabel: 'Delete stream',
        danger: true,
        typeToConfirm: stream.name,
      });
      if (!ok) return;
      await deleteStream(db, stream.id);
      notify({ kind: 'success', message: `${stream.name} was deleted` });
      onClose();
      navigate('/');
    } else if (what === 'empty') {
      const ok = await confirm({
        title: `Remove every transaction from ${stream.name}?`,
        message: 'All of its transactions and balance syncs are deleted, including transfers with other streams. Categories and settings stay.',
        confirmLabel: 'Remove all',
        danger: true,
        typeToConfirm: stream.name,
      });
      if (!ok) return;
      const r = await api.post<{ deleted: number }>(`/api/streams/${stream.id}/empty`);
      notify({ kind: 'success', message: `Removed ${r.deleted} transaction${r.deleted === 1 ? '' : 's'}` });
      onClose();
    } else {
      const ok = await confirm({
        title: `Leave ${stream.name}?`,
        message: 'It disappears from your streams. The owner can invite you again.',
        confirmLabel: 'Leave',
        danger: true,
      });
      if (!ok) return;
      await api.del(`/api/streams/${stream.id}/members/${me.user.id}`);
      notify({ kind: 'success', message: `You left ${stream.name}` });
      onClose();
      navigate('/');
    }
  });

  const errors: Record<string, string> = { ...local };
  for (const [col, msg] of Object.entries(save.fields)) errors[FIELD_OF[col] ?? col] ??= msg;

  const submit = () =>
    void save.run().then((id) => {
      if (!id) return;
      onClose();
      if (!stream) navigate(`/s/${id}`);
    });

  return (
    <Sheet
      open
      onClose={onClose}
      title={stream ? 'Stream settings' : 'New stream'}
      dismissible={!save.busy && !danger.busy}
      footer={
        <>
          <Button onClick={onClose} disabled={save.busy}>
            Cancel
          </Button>
          <Button variant="primary" busy={save.busy} onClick={submit} disabled={!owner && !!stream && role !== 'editor'}>
            {stream ? 'Save' : 'Create stream'}
          </Button>
        </>
      }
    >
      <form
        className="stack loose"
        onSubmit={(e) => {
          e.preventDefault();
          submit();
        }}
      >
        {!stream && (
          <p className="muted">
            A stream is one pot of money, like a bank account, savings or a credit card. Start with today's balance; add the money that comes and goes next.
          </p>
        )}
        <Field label="Name" error={errors.name}>
          {({ id, invalid }) => (
            <TextInput id={id} value={name} onChange={setName} invalid={invalid} maxLength={60} placeholder="e.g. Everyday account" data-autofocus={!stream || undefined} />
          )}
        </Field>
        <Field label="Colour" error={errors.color}>
          {() => <ColorPicker value={color} onChange={setColor} />}
        </Field>
        <div className="grid-2 collapse">
          <Field label="Starting balance" hint="Negative for money owed" error={errors.seed}>
            {({ id, invalid, describedBy }) => (
              <MoneyInput id={id} value={seed} onChange={setSeed} invalid={invalid} allowNegative aria-describedby={describedBy} />
            )}
          </Field>
          <Field label="On" hint="The balance at the start of this day" error={errors.seedDate}>
            {({ id, invalid, describedBy }) => <DateInput id={id} value={seedDate} onChange={setSeedDate} invalid={invalid} aria-describedby={describedBy} />}
          </Field>
        </div>
        <Field label="Warn me below" hint="The timeline flags days under this balance. Leave empty for $0." error={errors.alert}>
          {({ id, invalid, describedBy }) => (
            <MoneyInput id={id} value={alert} onChange={setAlert} invalid={invalid} allowNegative aria-describedby={describedBy} />
          )}
        </Field>
        {save.error && <Callout tone="danger">{save.error}</Callout>}
        <button type="submit" hidden />

        {stream && (
          <div className="stack" style={{ marginTop: 8 }}>
            <div className="section-title">Danger zone</div>
            {role !== 'viewer' && (
              <Button variant="danger-soft" icon="trash" busy={danger.busy} onClick={() => void danger.run('empty')}>
                Remove all transactions…
              </Button>
            )}
            {owner ? (
              <Button variant="danger-soft" icon="trash" busy={danger.busy} onClick={() => void danger.run('delete')}>
                Delete stream…
              </Button>
            ) : (
              <Button variant="danger-soft" icon="logout" busy={danger.busy} onClick={() => void danger.run('leave')}>
                Leave stream…
              </Button>
            )}
            {danger.error && <Callout tone="danger">{danger.error}</Callout>}
          </div>
        )}
      </form>
    </Sheet>
  );
}
