/**
 * Backups: download everything (yours, or the whole server for admins) as
 * one file, and restore a file over the current data (replace, not merge),
 * after showing what it contains and a typed confirmation.
 */
import { useRef, useState } from 'react';
import type { BackupScope, BackupSummaryDTO, RestoreResultDTO } from '../../shared/types.ts';
import { useAction } from '../lib/action.ts';
import { api, request } from '../lib/api.ts';
import { notify } from '../lib/notices.ts';
import { Button } from '../ui/Button.tsx';
import { confirm } from '../ui/confirm.tsx';
import { Callout } from '../ui/misc.tsx';
import { Sheet } from '../ui/Sheet.tsx';

const LABELS: Record<string, string> = {
  users: 'People',
  allowed_emails: 'Allowed emails',
  streams: 'Streams',
  stream_members: 'Memberships',
  categories: 'Categories',
  events: 'Transactions',
  event_exceptions: 'Occurrence changes',
};

function Counts({ counts }: { counts: Record<string, number> }) {
  return (
    <dl className="kv">
      {Object.entries(counts).map(([k, v]) => (
        <div key={k} style={{ display: 'contents' }}>
          <dt>{LABELS[k] ?? k}</dt>
          <dd className="num">{v.toLocaleString()}</dd>
        </div>
      ))}
    </dl>
  );
}

export function BackupPanel({ scope }: { scope: BackupScope }) {
  const file = useRef<HTMLInputElement>(null);
  const [picked, setPicked] = useState<{ name: string; text: string; summary: BackupSummaryDTO } | null>(null);
  const [result, setResult] = useState<RestoreResultDTO | null>(null);

  const download = useAction(async () => {
    const res = await request<Response>('GET', `/api/backup?scope=${scope}`, undefined, { rawResponse: true });
    const blob = await res.blob();
    const name = /filename="([^"]+)"/.exec(res.headers.get('content-disposition') ?? '')?.[1] ?? `budgie-${scope}-backup.json`;
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = name;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 10_000);
    notify({ kind: 'success', message: `Saved ${name}` });
  });

  const inspect = useAction(async (f: File) => {
    const text = await f.text();
    const summary = await api.post<BackupSummaryDTO>(`/api/backup/inspect?scope=${scope}`, undefined, { rawBody: text, headers: { 'content-type': 'application/json' } });
    setPicked({ name: f.name, text, summary });
  });

  const restore = useAction(async () => {
    if (!picked) return;
    const ok = await confirm({
      title: scope === 'full' ? 'Replace all data on the server?' : 'Replace your streams?',
      message:
        scope === 'full'
          ? 'Every account, stream and transaction on the server is replaced by the backup. A safety copy of the current data is saved on the server first. Changes people made offline since are discarded.'
          : 'Every stream you own is replaced by the ones in the backup. Streams others share with you are not affected.',
      confirmLabel: 'Replace',
      danger: true,
      typeToConfirm: 'REPLACE',
    });
    if (!ok) return;
    const r = await api.post<RestoreResultDTO>(`/api/backup/restore?scope=${scope}`, undefined, {
      rawBody: picked.text,
      headers: { 'content-type': 'application/json', 'x-budgie-confirm': 'overwrite' },
    });
    setPicked(null);
    setResult(r);
  });

  return (
    <div className="stack">
      <div className="row wrap">
        <Button icon="download" busy={download.busy} onClick={() => void download.run()}>
          Download backup
        </Button>
        <Button icon="upload" busy={inspect.busy} onClick={() => file.current?.click()}>
          Restore from a file…
        </Button>
        <input
          ref={file}
          type="file"
          accept="application/json,.json"
          hidden
          onChange={(e) => {
            const f = e.target.files?.[0];
            e.target.value = '';
            if (f) void inspect.run(f);
          }}
        />
      </div>
      {(download.error || inspect.error) && <Callout tone="danger">{download.error ?? inspect.error}</Callout>}

      {picked && (
        <Sheet
          open
          onClose={() => setPicked(null)}
          title="Restore this backup?"
          dismissible={!restore.busy}
          footer={
            <>
              <Button onClick={() => setPicked(null)} disabled={restore.busy}>
                Cancel
              </Button>
              <Button variant="danger" busy={restore.busy} onClick={() => void restore.run()}>
                Replace…
              </Button>
            </>
          }
        >
          <div className="stack loose">
            <p className="muted">
              <b style={{ color: 'var(--text)' }}>{picked.name}</b>, made {new Date(picked.summary.exportedAt).toLocaleString()} by Budgie{' '}
              {picked.summary.appVersion}.
            </p>
            <Counts counts={picked.summary.counts} />
            <Callout tone="warning">Restoring replaces data; it doesn't merge. Download a backup of the current data first if you might want it back.</Callout>
            {restore.error && <Callout tone="danger">{restore.error}</Callout>}
          </div>
        </Sheet>
      )}

      {result && (
        <Sheet open onClose={() => setResult(null)} title="Backup restored" footer={<Button variant="primary" onClick={() => setResult(null)}>Done</Button>}>
          <div className="stack loose">
            <p className="muted">Your devices update in a moment.</p>
            <Counts counts={result.counts} />
            {result.safetyBackup && <Callout>A copy of the replaced data was saved on the server as {result.safetyBackup}.</Callout>}
            {result.notes.length > 0 && (
              <Callout tone="warning">
                <ul style={{ margin: 0, paddingLeft: 18 }}>
                  {result.notes.map((n) => (
                    <li key={n}>{n}</li>
                  ))}
                </ul>
              </Callout>
            )}
          </div>
        </Sheet>
      )}
    </div>
  );
}
