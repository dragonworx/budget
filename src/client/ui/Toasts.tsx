/**
 * On-screen notices. The stack lives in the top layer and is raised again
 * whenever a notice arrives, so it shows above any open dialog.
 */
import { useLayoutEffect, useRef } from 'react';
import { dismiss, type Notice, notices } from '../lib/notices.ts';
import { useStore } from '../lib/store.ts';
import { Button, IconButton } from './Button.tsx';
import { Icon, type IconName } from './Icon.tsx';

const ICONS: Record<Notice['kind'], IconName> = { info: 'info', success: 'success', warning: 'alert', error: 'error' };

export function Toasts() {
  const list = useStore(notices);
  const ref = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const el = ref.current;
    if (!el) return;
    try {
      if (el.matches(':popover-open')) el.hidePopover();
      if (list.length > 0) el.showPopover();
    } catch {
      // Popover unsupported: the stack still shows (styled as fixed) below dialogs.
    }
  }, [list]);
  return (
    <div ref={ref} popover="manual" className="toasts" aria-live="polite" role="region" aria-label="Notifications">
      {list.map((n) => (
        <div key={n.id} className="toast" data-kind={n.kind} role={n.kind === 'error' ? 'alert' : 'status'}>
          <Icon name={ICONS[n.kind]} />
          <div className="grow">
            {n.title && (
              <div className="t-title">
                {n.title}
                {n.count > 1 && <span className="badge count">×{n.count}</span>}
              </div>
            )}
            <div className="t-msg">
              {n.message}
              {!n.title && n.count > 1 && <span className="badge count">×{n.count}</span>}
            </div>
            {n.detail && (
              <details>
                <summary>Details</summary>
                <pre>{n.detail}</pre>
              </details>
            )}
            {n.action && (
              <div style={{ marginTop: 8 }}>
                <Button
                  size="sm"
                  onClick={() => {
                    n.action?.run();
                    dismiss(n.id);
                  }}
                >
                  {n.action.label}
                </Button>
              </div>
            )}
          </div>
          <IconButton icon="x" label="Dismiss" size="sm" onClick={() => dismiss(n.id)} />
        </div>
      ))}
    </div>
  );
}
