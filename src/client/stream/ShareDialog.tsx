/**
 * Sharing a stream: who has access, invite links (one person each, 14 days),
 * and changing or removing access. Invitations are links the owner sends
 * however they like; nothing is emailed.
 */
import { useQuery } from '@tanstack/react-query';
import { useState } from 'react';
import type { InviteDTO, MemberDTO, ShareRole, StreamDTO } from '../../shared/types.ts';
import { useSession } from '../app/hooks.ts';
import { useAction } from '../lib/action.ts';
import { api } from '../lib/api.ts';
import { notify } from '../lib/notices.ts';
import { Button, IconButton } from '../ui/Button.tsx';
import { confirm } from '../ui/confirm.tsx';
import { Field, Segmented, Select, TextInput } from '../ui/fields.tsx';
import { Avatar, Callout, Spinner } from '../ui/misc.tsx';
import { Sheet } from '../ui/Sheet.tsx';

const ROLE_LABEL: Record<ShareRole, string> = { viewer: 'Can view', editor: 'Can edit' };

async function copy(text: string): Promise<void> {
  try {
    await navigator.clipboard.writeText(text);
    notify({ kind: 'success', message: 'Link copied' });
  } catch {
    notify({ kind: 'warning', message: 'Copying was blocked: select the link and copy it yourself.' });
  }
}

function expiresIn(iso: string): string {
  const days = Math.ceil((Date.parse(iso) - Date.now()) / 86_400_000);
  if (days <= 0) return 'Expired';
  return days === 1 ? 'Expires tomorrow' : `Expires in ${days} days`;
}

export function ShareDialog({ stream, members, isOwner, onClose }: { stream: StreamDTO; members: MemberDTO[]; isOwner: boolean; onClose: () => void }) {
  const { me } = useSession();
  const invites = useQuery({
    queryKey: ['invites', stream.id],
    queryFn: () => api.get<InviteDTO[]>(`/api/streams/${stream.id}/invites`),
    enabled: isOwner,
  });
  const [email, setEmail] = useState('');
  const [role, setRole] = useState<ShareRole>('editor');
  const [link, setLink] = useState<{ email: string; url: string } | null>(null);

  const invite = useAction(async () => {
    const inv = await api.post<InviteDTO>(`/api/streams/${stream.id}/invites`, { email, role });
    setLink({ email: inv.email, url: inv.url ?? '' });
    setEmail('');
    await invites.refetch();
  });

  const act = useAction(async (fn: () => Promise<unknown>) => {
    await fn();
    await invites.refetch();
  });

  const renew = (inv: InviteDTO) =>
    void act.run(async () => {
      const r = await api.post<InviteDTO>(`/api/invites/${inv.id}/renew`);
      setLink({ email: r.email, url: r.url ?? '' });
    });

  const share = async (url: string) => {
    if (navigator.share) {
      try {
        await navigator.share({ title: `Join ${stream.name} on Budgie`, url });
        return;
      } catch (e) {
        if (e instanceof DOMException && e.name === 'AbortError') return;
      }
    }
    await copy(url);
  };

  return (
    <Sheet open onClose={onClose} title={`Share ${stream.name}`} width={560}>
      <div className="stack loose">
        <div className="stack">
          <div className="section-title">People with access</div>
          <div className="list">
            {members.map((m) => (
              <div className="item" key={m.id}>
                <Avatar name={m.name} email={m.email} picture={m.pictureUrl} />
                <div className="grow">
                  <div className="ellipsis" style={{ fontWeight: 600 }}>
                    {m.name ?? m.email}
                    {m.userId === me.user.id && <span className="muted"> (you)</span>}
                  </div>
                  <div className="sub ellipsis">{m.email}</div>
                </div>
                {m.role === 'owner' ? (
                  <span className="badge accent">Owner</span>
                ) : isOwner ? (
                  <>
                    <div style={{ width: 128 }}>
                      <Select<ShareRole>
                        value={m.role}
                        onChange={(r) => void act.run(() => api.patch(`/api/streams/${stream.id}/members/${m.userId}`, { role: r }))}
                        options={[
                          { value: 'viewer', label: ROLE_LABEL.viewer },
                          { value: 'editor', label: ROLE_LABEL.editor },
                        ]}
                      />
                    </div>
                    <IconButton
                      icon="x"
                      label={`Remove ${m.name ?? m.email}`}
                      onClick={() =>
                        void (async () => {
                          const ok = await confirm({
                            title: `Remove ${m.name ?? m.email}?`,
                            message: `They lose access to ${stream.name} straight away.`,
                            confirmLabel: 'Remove',
                            danger: true,
                          });
                          if (ok) await act.run(() => api.del(`/api/streams/${stream.id}/members/${m.userId}`));
                        })()
                      }
                    />
                  </>
                ) : (
                  <span className="badge">{ROLE_LABEL[m.role]}</span>
                )}
              </div>
            ))}
          </div>
        </div>

        {isOwner ? (
          <>
            <form
              className="stack"
              onSubmit={(e) => {
                e.preventDefault();
                void invite.run();
              }}
            >
              <div className="section-title">Invite someone</div>
              <Field label="Their Google account email" error={invite.fields.email ?? invite.error}>
                {({ id, invalid }) => (
                  <TextInput
                    id={id}
                    type="email"
                    inputMode="email"
                    autoComplete="off"
                    autoCapitalize="off"
                    spellCheck={false}
                    value={email}
                    onChange={setEmail}
                    invalid={invalid}
                    placeholder="name@example.com"
                  />
                )}
              </Field>
              <Segmented<ShareRole>
                label="Access"
                value={role}
                onChange={setRole}
                options={[
                  { value: 'editor', label: ROLE_LABEL.editor, icon: 'edit' },
                  { value: 'viewer', label: ROLE_LABEL.viewer, icon: 'eye' },
                ]}
              />
              <Button variant="primary" type="submit" icon="link" busy={invite.busy} disabled={email.trim() === ''}>
                Create invite link
              </Button>
            </form>

            {link && (
              <Callout icon="link">
                <div className="stack tight">
                  <div>
                    Send this link to <b>{link.email}</b>. It works for 14 days, for that Google account only.
                  </div>
                  <input className="input" readOnly value={link.url} onFocus={(e) => e.currentTarget.select()} aria-label="Invite link" />
                  <div className="row">
                    <Button size="sm" icon="copy" onClick={() => void copy(link.url)}>
                      Copy
                    </Button>
                    <Button size="sm" icon="upload" onClick={() => void share(link.url)}>
                      Share…
                    </Button>
                  </div>
                </div>
              </Callout>
            )}

            <div className="stack">
              <div className="section-title">Pending invites</div>
              {invites.isLoading ? (
                <Spinner label="Loading invites…" />
              ) : invites.error ? (
                <Callout tone="danger">{invites.error.message}</Callout>
              ) : (invites.data ?? []).length === 0 ? (
                <p className="muted" style={{ fontSize: 14 }}>
                  No invites waiting.
                </p>
              ) : (
                <div className="list">
                  {(invites.data ?? []).map((inv) => (
                    <div className="item" key={inv.id}>
                      <div className="grow">
                        <div className="ellipsis" style={{ fontWeight: 600 }}>
                          {inv.email}
                        </div>
                        <div className="sub">
                          {ROLE_LABEL[inv.role]} · {expiresIn(inv.expiresAt)}
                        </div>
                      </div>
                      <Button size="sm" icon="link" onClick={() => renew(inv)} disabled={act.busy}>
                        New link
                      </Button>
                      <IconButton icon="trash" label={`Cancel the invite for ${inv.email}`} onClick={() => void act.run(() => api.del(`/api/invites/${inv.id}`))} />
                    </div>
                  ))}
                </div>
              )}
            </div>
          </>
        ) : (
          <p className="muted">Only the owner can invite people or change access.</p>
        )}
        {act.error && <Callout tone="danger">{act.error}</Callout>}
      </div>
    </Sheet>
  );
}
