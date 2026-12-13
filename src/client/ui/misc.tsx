import type { ReactNode } from 'react';
import { formatMoney, type MoneyFormat } from '../../shared/money.ts';
import { Icon, type IconName } from './Icon.tsx';

export function Money({
  cents,
  tone,
  className,
  ...format
}: MoneyFormat & { cents: number; tone?: 'auto' | 'sign' | 'none'; className?: string }) {
  const cls =
    tone === 'sign' ? (cents > 0 ? 'credit' : cents < 0 ? 'debit' : '') : tone === 'auto' ? (cents < 0 ? 'debit' : '') : '';
  return <span className={['num', cls, className].filter(Boolean).join(' ')}>{formatMoney(cents, format)}</span>;
}

export function Avatar({ name, email, picture, size }: { name: string | null; email: string; picture: string | null; size?: 'sm' }) {
  const initials = (name ?? email)
    .split(/[\s@._-]+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((p) => p[0]!.toUpperCase())
    .join('');
  return (
    <span className={['avatar', size].filter(Boolean).join(' ')} aria-hidden="true">
      {picture ? <img src={picture} alt="" referrerPolicy="no-referrer" loading="lazy" /> : initials || '?'}
    </span>
  );
}

export function Empty({ icon, title, children, action }: { icon: IconName; title: string; children?: ReactNode; action?: ReactNode }) {
  return (
    <div className="empty">
      <div className="icon-circle">
        <Icon name={icon} size="lg" />
      </div>
      <h2>{title}</h2>
      {children && <p>{children}</p>}
      {action}
    </div>
  );
}

export function Spinner({ label }: { label?: string }) {
  return (
    <span className="row muted" role="status">
      <span className="spinner" aria-hidden="true" />
      {label && <span>{label}</span>}
    </span>
  );
}

export function Callout({ tone, icon, children }: { tone?: 'warning' | 'danger'; icon?: IconName; children: ReactNode }) {
  return (
    <div className={['callout', tone].filter(Boolean).join(' ')}>
      <Icon name={icon ?? (tone ? 'alert' : 'info')} size="sm" />
      <div className="grow">{children}</div>
    </div>
  );
}
