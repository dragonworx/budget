/**
 * A modal that is a bottom sheet on phones and a centred dialog on wider
 * screens. Built on <dialog>: focus stays inside, Escape closes, and the page
 * behind can't be scrolled or clicked.
 */
import { type CSSProperties, type ReactNode, useEffect, useLayoutEffect, useRef } from 'react';
import { createPortal } from 'react-dom';
import { IconButton } from './Button.tsx';

let openCount = 0;

function lockScroll(): () => void {
  openCount++;
  document.documentElement.style.overflow = 'hidden';
  return () => {
    openCount--;
    if (openCount === 0) document.documentElement.style.overflow = '';
  };
}

export interface SheetProps {
  open: boolean;
  onClose: () => void;
  title: ReactNode;
  children: ReactNode;
  footer?: ReactNode;
  /** Desktop width in px (default 520). */
  width?: number;
  /** Escape, the backdrop and swiping down close it (default true). Off while saving. */
  dismissible?: boolean;
  /** Extra header actions, left of the close button. */
  actions?: ReactNode;
  className?: string;
}

export function Sheet(props: SheetProps) {
  if (!props.open) return null;
  return createPortal(<SheetDialog {...props} />, document.body);
}

function SheetDialog({ onClose, title, children, footer, width, dismissible = true, actions, className }: SheetProps) {
  const ref = useRef<HTMLDialogElement>(null);
  const panel = useRef<HTMLDivElement>(null);
  const downOutside = useRef(false);
  const closeRef = useRef(onClose);
  closeRef.current = onClose;
  const dismissRef = useRef(dismissible);
  dismissRef.current = dismissible;

  useLayoutEffect(() => {
    const d = ref.current;
    if (d && !d.open) {
      d.showModal();
      // React's autoFocus runs before the dialog is shown, when nothing in it
      // can take focus; data-autofocus marks the field to start in instead.
      d.querySelector<HTMLElement>('[data-autofocus]')?.focus({ preventScroll: true });
    }
    // A focused control that goes away (an invite cancelled, a row deleted) leaves focus on
    // <body>, outside the dialog: bring it back so keyboard and screen reader users stay here.
    const lost = new MutationObserver(() => {
      if (d?.open && (document.activeElement === null || document.activeElement === document.body)) d.focus({ preventScroll: true });
    });
    if (d) lost.observe(d, { childList: true, subtree: true });
    return () => {
      lost.disconnect();
      if (d?.open) d.close();
    };
  }, []);
  useEffect(() => lockScroll(), []);

  // Swipe down on the header to close (phones).
  const drag = useRef<{ y: number; id: number } | null>(null);
  const onHeadDown = (e: React.PointerEvent) => {
    if (e.pointerType !== 'touch' || !dismissRef.current) return;
    if ((e.target as HTMLElement).closest('button')) return;
    drag.current = { y: e.clientY, id: e.pointerId };
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
  };
  const onHeadMove = (e: React.PointerEvent) => {
    const d = drag.current;
    if (!d || d.id !== e.pointerId || !panel.current) return;
    const dy = Math.max(0, e.clientY - d.y);
    panel.current.style.transform = `translateY(${dy}px)`;
    panel.current.style.transition = 'none';
  };
  const onHeadUp = (e: React.PointerEvent) => {
    const d = drag.current;
    drag.current = null;
    if (!d || !panel.current) return;
    const dy = e.clientY - d.y;
    panel.current.style.transition = 'transform .2s ease';
    if (dy > 110) closeRef.current();
    else panel.current.style.transform = '';
  };

  return (
    <dialog
      ref={ref}
      tabIndex={-1}
      className={['sheet', className].filter(Boolean).join(' ')}
      onCancel={(e) => {
        e.preventDefault();
        if (dismissRef.current) closeRef.current();
      }}
    >
      <div
        className="sheet-wrap"
        onPointerDown={(e) => {
          downOutside.current = e.target === e.currentTarget;
        }}
        onClick={(e) => {
          if (e.target === e.currentTarget && downOutside.current && dismissRef.current) closeRef.current();
        }}
      >
        <div className="sheet-panel" ref={panel} style={width ? ({ '--sheet-w': `${width}px` } as CSSProperties) : undefined}>
          <div onPointerDown={onHeadDown} onPointerMove={onHeadMove} onPointerUp={onHeadUp} onPointerCancel={onHeadUp}>
            <div className="sheet-grab" aria-hidden="true" />
            <div className="sheet-head">
              <h2>{title}</h2>
              {actions}
              <IconButton icon="x" label="Close" onClick={() => closeRef.current()} disabled={!dismissible} />
            </div>
          </div>
          <div className="sheet-body">{children}</div>
          {footer && <div className="sheet-foot">{footer}</div>}
        </div>
      </div>
    </dialog>
  );
}
