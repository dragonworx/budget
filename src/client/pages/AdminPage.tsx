/** Administration: people, who may sign up, and whole-server backups. */
import { useQuery } from '@tanstack/react-query';
import { useState } from 'react';
import type { AdminUserDTO, AllowEntryDTO } from '../../shared/types.ts';
import { AppHeader } from '../app/Shell.tsx';
import { useSession } from '../app/hooks.ts';
import { useAction } from '../lib/action.ts';
import { api } from '../lib/api.ts';
import { Button, IconButton } from '../ui/Button.tsx';
import { confirm } from '../ui/confirm.tsx';
import { Field, TextInput } from '../ui/fields.tsx';
import { Avatar, Callout, Empty, Spinner } from '../ui/misc.tsx';
import { BackupPanel } from './BackupPanel.tsx';

export function AdminPage() {
  const { me } = useSession();
  if (!me.user.isAdmin) {
    return (
      <>
        <AppHeader back="/" title="Administration" />
        <main className="page narrow">
          <Empty icon="lock" title="Administrators only">
            Ask an administrator if you need access.
          </Empty>
        </main>
      </>
    );
  }
  return (
    <>
      <AppHeader back="/" title="Administration" />
      <main className="page stack loose">
        <Users meId={me.user.id} />
        <Allowlist />
        <section className="settings-section">
          <h2>Server backup</h2>
          <p>Everything on the server: every account, stream and transaction. Restoring replaces it all.</p>
          <BackupPanel scope="full" />
        </section>
      </main>
    </>
  );
}

function Users({ meId }: { meId: string }) {
  const users = useQuery({ queryKey: ['admin-users'], queryFn: () => api.get<AdminUserDTO[]>('/api/admin/users') });
  const act = useAction(async (id: string, patch: { isAdmin?: boolean; disabled?: boolean }) => {
    await api.patch(`/api/admin/users/${id}`, patch);
    await users.refetch();
  });
  return (
    <section className="settings-section">
      <h2>People</h2>
      {users.isLoading ? (
        <Spinner label="Loading…" />
      ) : users.error ? (
        <Callout tone="danger">{users.error.message}</Callout>
      ) : (
        <div className="table-wrap">
          <table className="data">
            <thead>
              <tr>
                <th>Person</th>
                <th>Streams</th>
                <th>Last sign-in</th>
                <th>Admin</th>
                <th>Access</th>
              </tr>
            </thead>
            <tbody>
              {(users.data ?? []).map((u) => (
                <tr key={u.id}>
                  <td>
                    <div className="row">
                      <Avatar name={u.name} email={u.email} picture={u.pictureUrl} size="sm" />
                      <div>
                        <div style={{ fontWeight: 600 }}>{u.name ?? '—'}</div>
                        <div className="muted" style={{ fontSize: 12.5 }}>
                          {u.email}
                        </div>
                      </div>
                    </div>
                  </td>
                  <td className="num">{u.streamCount}</td>
                  <td className="muted">{u.lastLoginAt ? new Date(u.lastLoginAt).toLocaleDateString() : 'Never'}</td>
                  <td>
                    <input
                      type="checkbox"
                      aria-label={`${u.email} is an administrator`}
                      checked={u.isAdmin}
                      disabled={u.id === meId || act.busy}
                      onChange={(e) => void act.run(u.id, { isAdmin: e.target.checked })}
                      style={{ accentColor: 'var(--accent)', width: 18, height: 18 }}
                    />
                  </td>
                  <td>
                    {u.id === meId ? (
                      <span className="badge accent">You</span>
                    ) : (
                      <Button
                        size="sm"
                        variant={u.disabled ? 'secondary' : 'danger-soft'}
                        disabled={act.busy}
                        onClick={() =>
                          void (async () => {
                            if (!u.disabled) {
                              const ok = await confirm({
                                title: `Disable ${u.email}?`,
                                message: 'They are signed out everywhere and can’t sign in. Their streams stay.',
                                confirmLabel: 'Disable',
                                danger: true,
                              });
                              if (!ok) return;
                            }
                            await act.run(u.id, { disabled: !u.disabled });
                          })()
                        }
                      >
                        {u.disabled ? 'Enable' : 'Disable'}
                      </Button>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {act.error && <Callout tone="danger">{act.error}</Callout>}
    </section>
  );
}

function Allowlist() {
  const list = useQuery({ queryKey: ['allowlist'], queryFn: () => api.get<AllowEntryDTO[]>('/api/admin/allowlist') });
  const [pattern, setPattern] = useState('');
  const add = useAction(async () => {
    await api.post('/api/admin/allowlist', { pattern });
    setPattern('');
    await list.refetch();
  });
  const remove = useAction(async (p: string) => {
    await api.del(`/api/admin/allowlist/${encodeURIComponent(p)}`);
    await list.refetch();
  });
  return (
    <section className="settings-section">
      <h2>Who can sign up</h2>
      <p>
        People invited to a stream can always sign in. Add email addresses or whole domains (like <code>@example.com</code>) to let others create
        an account.
      </p>
      <form
        className="row"
        style={{ alignItems: 'flex-start' }}
        onSubmit={(e) => {
          e.preventDefault();
          void add.run();
        }}
      >
        <Field className="grow" error={add.fields.pattern ?? add.error}>
          {({ id, invalid }) => (
            <TextInput id={id} value={pattern} onChange={setPattern} invalid={invalid} placeholder="name@example.com or @example.com" autoCapitalize="off" spellCheck={false} />
          )}
        </Field>
        <Button variant="primary" type="submit" busy={add.busy} disabled={pattern.trim() === ''} style={{ minHeight: 44 }}>
          Add
        </Button>
      </form>
      {list.isLoading ? (
        <Spinner />
      ) : (list.data ?? []).length === 0 ? (
        <p className="muted">No one yet.</p>
      ) : (
        <div className="list">
          {(list.data ?? []).map((a) => (
            <div className="item" key={a.pattern}>
              <div className="grow" style={{ fontWeight: 600 }}>
                {a.pattern}
              </div>
              <IconButton icon="trash" label={`Remove ${a.pattern}`} onClick={() => void remove.run(a.pattern)} />
            </div>
          ))}
        </div>
      )}
      {remove.error && <Callout tone="danger">{remove.error}</Callout>}
    </section>
  );
}
