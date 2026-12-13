/** Promise-based confirmation dialogs: `if (await confirm({...})) ...`. */
import { type ReactNode, useState } from 'react';
import { createStore, useStore } from '../lib/store.ts';
import { Button } from './Button.tsx';
import { Field, TextInput } from './fields.tsx';
import { Sheet } from './Sheet.tsx';

export interface ConfirmOptions {
  title: string;
  message: ReactNode;
  confirmLabel?: string;
  cancelLabel?: string;
  danger?: boolean;
  /** The person must type this exactly to confirm (for irreversible actions). */
  typeToConfirm?: string;
}

const pending = createStore<(ConfirmOptions & { resolve: (ok: boolean) => void }) | null>(null);

export function confirm(options: ConfirmOptions): Promise<boolean> {
  pending.get()?.resolve(false);
  return new Promise((resolve) => pending.set({ ...options, resolve }));
}

export function ConfirmHost() {
  const p = useStore(pending);
  if (!p) return null;
  return <ConfirmDialog key={p.title + String(p.typeToConfirm)} p={p} />;
}

function ConfirmDialog({ p }: { p: ConfirmOptions & { resolve: (ok: boolean) => void } }) {
  const [typed, setTyped] = useState('');
  const done = (ok: boolean) => {
    pending.set(null);
    p.resolve(ok);
  };
  const ready = !p.typeToConfirm || typed.trim() === p.typeToConfirm;
  return (
    <Sheet
      open
      onClose={() => done(false)}
      title={p.title}
      width={460}
      footer={
        <>
          {/* Start on Cancel when the action can't be undone, so Enter never destroys anything by accident. */}
          <Button onClick={() => done(false)} data-autofocus={(p.danger && !p.typeToConfirm) || undefined}>
            {p.cancelLabel ?? 'Cancel'}
          </Button>
          <Button variant={p.danger ? 'danger' : 'primary'} disabled={!ready} onClick={() => done(true)} data-autofocus={(!p.danger && !p.typeToConfirm) || undefined}>
            {p.confirmLabel ?? 'Confirm'}
          </Button>
        </>
      }
    >
      <form
        className="stack"
        onSubmit={(e) => {
          e.preventDefault();
          if (ready) done(true);
        }}
      >
        <div className="muted">{p.message}</div>
        {p.typeToConfirm && (
          <Field label={<>Type <b style={{ color: 'var(--text)' }}>{p.typeToConfirm}</b> to confirm</>}>
            {({ id }) => <TextInput id={id} value={typed} onChange={setTyped} data-autofocus autoComplete="off" autoCapitalize="off" spellCheck={false} />}
          </Field>
        )}
      </form>
    </Sheet>
  );
}
