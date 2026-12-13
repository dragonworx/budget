/**
 * Drop-down menus. They live in the browser's top layer (popover), so they
 * show above dialogs, close on outside click or Escape, and are positioned
 * next to their button.
 */
import { autoUpdate, flip, offset, type Placement, shift, size, useFloating } from '@floating-ui/react-dom';
import { createContext, type ReactNode, useCallback, useContext, useId, useRef, useState } from 'react';
import { Icon, type IconName } from './Icon.tsx';

const MenuCtx = createContext<() => void>(() => {});

export interface MenuTriggerProps {
  ref: (el: HTMLElement | null) => void;
  onClick: () => void;
  'aria-haspopup': 'menu';
  'aria-expanded': boolean;
  'aria-controls': string;
}

export function Menu({
  trigger,
  children,
  placement = 'bottom-end',
  label,
}: {
  trigger: (p: MenuTriggerProps) => ReactNode;
  children: ReactNode;
  placement?: Placement;
  label?: string;
}) {
  const id = useId();
  const [open, setOpen] = useState(false);
  const menuEl = useRef<HTMLDivElement | null>(null);
  const { refs, floatingStyles } = useFloating({
    placement,
    strategy: 'fixed',
    open,
    whileElementsMounted: autoUpdate,
    middleware: [
      offset(6),
      flip({ padding: 8 }),
      shift({ padding: 8 }),
      size({
        padding: 8,
        apply({ availableHeight, elements }) {
          const el = elements.floating;
          if (!el.matches(':popover-open')) return;
          const max = `${Math.max(160, Math.min(560, availableHeight))}px`;
          // Written on the next frame: resizing the menu inside autoUpdate's ResizeObserver
          // callback trips the browser's ResizeObserver loop guard.
          if (el.style.maxHeight !== max) requestAnimationFrame(() => (el.style.maxHeight = max));
        },
      }),
    ],
  });
  const close = useCallback(() => menuEl.current?.hidePopover(), []);
  const setMenu = useCallback(
    (el: HTMLDivElement | null) => {
      menuEl.current = el;
      refs.setFloating(el);
    },
    [refs],
  );
  return (
    <>
      {trigger({
        ref: refs.setReference,
        onClick: () => menuEl.current?.togglePopover(),
        'aria-haspopup': 'menu',
        'aria-expanded': open,
        'aria-controls': id,
      })}
      <div
        id={id}
        ref={setMenu}
        popover="auto"
        role="menu"
        aria-label={label}
        className="menu"
        style={floatingStyles}
        onToggle={(e) => {
          const isOpen = e.newState === 'open';
          setOpen(isOpen);
          if (isOpen) requestAnimationFrame(() => menuEl.current?.querySelector<HTMLElement>('[role^="menuitem"]')?.focus());
        }}
        onKeyDown={(e) => {
          if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
          e.preventDefault();
          const items = [...(menuEl.current?.querySelectorAll<HTMLElement>('[role^="menuitem"]:not(:disabled)') ?? [])];
          const i = items.indexOf(document.activeElement as HTMLElement);
          const next = e.key === 'ArrowDown' ? (i + 1) % items.length : (i - 1 + items.length) % items.length;
          items[next]?.focus();
        }}
      >
        {/* Rendered while closed too, so the menu has its real size the moment it opens. */}
        <MenuCtx.Provider value={close}>{children}</MenuCtx.Provider>
      </div>
    </>
  );
}

export function MenuItem({
  icon,
  children,
  onSelect,
  danger,
  checked,
  disabled,
}: {
  icon?: IconName;
  children: ReactNode;
  onSelect: () => void;
  danger?: boolean;
  checked?: boolean;
  disabled?: boolean;
}) {
  const close = useContext(MenuCtx);
  return (
    <button
      type="button"
      role={checked === undefined ? 'menuitem' : 'menuitemradio'}
      aria-checked={checked}
      className={['menu-item', danger && 'danger'].filter(Boolean).join(' ')}
      disabled={disabled}
      onClick={() => {
        close();
        onSelect();
      }}
    >
      {icon && <Icon name={icon} size="sm" />}
      <span className="grow ellipsis">{children}</span>
    </button>
  );
}

export function MenuSeparator() {
  return <div className="menu-sep" role="separator" />;
}

export function MenuLabel({ children }: { children: ReactNode }) {
  return <div className="menu-label">{children}</div>;
}
