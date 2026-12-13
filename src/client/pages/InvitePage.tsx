/** Accepting an invitation link (/invite/<token>). */
import { useQuery } from '@tanstack/react-query';
import { useEffect, useState } from 'react';
import { Link, useLocation } from 'wouter';
import type { InvitePreviewDTO } from '../../shared/types.ts';
import { AppHeader, signOutFlow } from '../app/Shell.tsx';
import { useSession } from '../app/hooks.ts';
import { useMyStreams } from '../data/hooks.ts';
import { useAction } from '../lib/action.ts';
import { api } from '../lib/api.ts';
import { Button } from '../ui/Button.tsx';
import { Callout, Empty, Spinner } from '../ui/misc.tsx';

export function InvitePage({ token }: { token: string }) {
  const { me } = useSession();
  const [, navigate] = useLocation();
  const preview = useQuery({
    queryKey: ['invite', token],
    queryFn: () => api.post<InvitePreviewDTO>('/api/invites/preview', { token }),
    retry: false,
  });
  const [accepted, setAccepted] = useState<string | null>(null);
  const { streams } = useMyStreams(me.user.id);
  const accept = useAction(async () => {
    const r = await api.post<{ streamId: string }>('/api/invites/accept', { token });
    setAccepted(r.streamId);
  });

  // Open the stream once it has synced to this device.
  useEffect(() => {
    if (accepted && streams.some((s) => s.id === accepted)) navigate(`/s/${accepted}`, { replace: true });
  }, [accepted, streams, navigate]);

  const p = preview.data;
  return (
    <>
      <AppHeader back="/" title="Invitation" />
      <main className="page narrow">
        {preview.isLoading ? (
          <Spinner label="Checking the invitation…" />
        ) : preview.error || !p ? (
          <Empty icon="alert" title="This invitation can't be used" action={<Link href="/" className="btn primary">Go to your streams</Link>}>
            {preview.error?.message ?? 'It may have expired or been cancelled. Ask for a new link.'}
          </Empty>
        ) : accepted ? (
          <Empty icon="sync" title={`Opening ${p.streamName}…`}>
            <Spinner label="Syncing it to this device" />
          </Empty>
        ) : (
          <div className="card pad stack loose">
            <div className="stack tight">
              <h1>{p.streamName}</h1>
              <p className="muted">
                {p.invitedBy ? `${p.invitedBy.name ?? p.invitedBy.email} invited ${p.email}` : `An invitation for ${p.email}`} to{' '}
                {p.role === 'editor' ? 'view and edit' : 'view'} this stream.
              </p>
            </div>
            {p.alreadyMember ? (
              <>
                <Callout>You already have access to this stream.</Callout>
                <Button variant="primary" onClick={() => navigate(`/s/${p.streamId}`)}>
                  Open it
                </Button>
              </>
            ) : p.status !== 'pending' ? (
              <Callout tone="warning">
                This invitation {p.status === 'expired' ? 'has expired' : p.status === 'revoked' ? 'was cancelled' : 'was already used'}. Ask for a new
                link.
              </Callout>
            ) : p.emailMismatch ? (
              <>
                <Callout tone="warning">
                  It's for <b>{p.email}</b>, but you're signed in as <b>{me.user.email}</b>. Sign in with that Google account to accept it.
                </Callout>
                <Button onClick={() => void signOutFlow(false)}>Sign out</Button>
              </>
            ) : (
              <>
                {accept.error && <Callout tone="danger">{accept.error}</Callout>}
                <div className="row">
                  <Button variant="primary" size="lg" busy={accept.busy} onClick={() => void accept.run()}>
                    Accept invitation
                  </Button>
                  <Link href="/" className="btn ghost lg">
                    Not now
                  </Link>
                </div>
              </>
            )}
          </div>
        )}
      </main>
    </>
  );
}
