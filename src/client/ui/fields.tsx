import { type InputHTMLAttributes, type ReactNode, useId } from 'react';
import { LANE_COLORS } from '../../shared/palette.ts';
import { Icon, type IconName } from './Icon.tsx';

export function Field({
  label,
  hint,
  error,
  children,
  className,
}: {
  label?: ReactNode;
  hint?: ReactNode;
  error?: string | null | undefined;
  /** Receives the id to put on the control and the ids describing it. */
  children: (ids: { id: string; describedBy: string | undefined; invalid: boolean }) => ReactNode;
  className?: string;
}) {
  const id = useId();
  const hintId = hint ? `${id}-hint` : '';
  const errId = error ? `${id}-err` : '';
  const describedBy = [hintId, errId].filter(Boolean).join(' ') || undefined;
  return (
    <div className={['field', className].filter(Boolean).join(' ')}>
      {label && <label htmlFor={id}>{label}</label>}
      {children({ id, describedBy, invalid: !!error })}
      {error ? (
        <div className="error" id={errId} role="alert">
          {error}
        </div>
      ) : hint ? (
        <div className="hint" id={hintId}>
          {hint}
        </div>
      ) : null}
    </div>
  );
}

type InputProps = Omit<InputHTMLAttributes<HTMLInputElement>, 'onChange' | 'value'> & {
  value: string;
  onChange: (v: string) => void;
  invalid?: boolean;
};

export function TextInput({ value, onChange, invalid, className, ...rest }: InputProps) {
  return (
    <input
      className={['input', className].filter(Boolean).join(' ')}
      value={value}
      onChange={(e) => onChange(e.target.value)}
      aria-invalid={invalid || undefined}
      {...rest}
    />
  );
}

/** Money as typed text: "1,250.50". Parse with parseMoney when saving. */
export function MoneyInput({ value, onChange, invalid, big, allowNegative, ...rest }: InputProps & { big?: boolean; allowNegative?: boolean }) {
  return (
    <div className={['money-input', big && 'big'].filter(Boolean).join(' ')}>
      <span className="prefix" aria-hidden="true">
        $
      </span>
      <input
        className="input num"
        inputMode={allowNegative ? 'text' : 'decimal'}
        autoComplete="off"
        enterKeyHint="done"
        value={value}
        onChange={(e) => onChange(e.target.value.replace(/[^\d.,\-−]/g, ''))}
        aria-invalid={invalid || undefined}
        placeholder="0.00"
        {...rest}
      />
    </div>
  );
}

export function DateInput({ value, onChange, invalid, ...rest }: InputProps) {
  return (
    <input
      type="date"
      className="input"
      min="1900-01-01"
      max="2199-12-31"
      value={value}
      onChange={(e) => onChange(e.target.value)}
      aria-invalid={invalid || undefined}
      {...rest}
    />
  );
}

export function Select<T extends string>({
  value,
  onChange,
  options,
  id,
  invalid,
  describedBy,
  disabled,
}: {
  value: T;
  onChange: (v: T) => void;
  options: readonly { value: T; label: string; disabled?: boolean }[];
  id?: string;
  invalid?: boolean;
  describedBy?: string | undefined;
  disabled?: boolean;
}) {
  return (
    <select
      id={id}
      className="select"
      value={value}
      disabled={disabled}
      aria-invalid={invalid || undefined}
      aria-describedby={describedBy}
      onChange={(e) => onChange(e.target.value as T)}
    >
      {options.map((o) => (
        <option key={o.value} value={o.value} disabled={o.disabled}>
          {o.label}
        </option>
      ))}
    </select>
  );
}

export interface SegmentOption<T extends string> {
  value: T;
  label: string;
  icon?: IconName;
  /** For colour accents (data-kind). */
  kind?: string;
  /** Accessible name when the label is empty (icon only). */
  title?: string;
}

export function Segmented<T extends string>({
  value,
  onChange,
  options,
  label,
  className,
}: {
  value: T;
  onChange: (v: T) => void;
  options: readonly SegmentOption<T>[];
  label: string;
  className?: string;
}) {
  return (
    <div className={['segmented', className].filter(Boolean).join(' ')} role="group" aria-label={label}>
      {options.map((o) => (
        <button
          key={o.value}
          type="button"
          aria-pressed={o.value === value}
          data-kind={o.kind}
          aria-label={o.label ? undefined : o.title}
          title={o.title}
          onClick={() => onChange(o.value)}
        >
          {o.icon && <Icon name={o.icon} size="sm" />}
          {o.label}
        </button>
      ))}
    </div>
  );
}

export function Switch({ checked, onChange, label, hint }: { checked: boolean; onChange: (v: boolean) => void; label: ReactNode; hint?: ReactNode }) {
  return (
    <label className="switch">
      <input type="checkbox" role="switch" checked={checked} onChange={(e) => onChange(e.target.checked)} />
      <span className="grow">
        <span style={{ fontWeight: 600 }}>{label}</span>
        {hint && <span className="muted" style={{ display: 'block', fontSize: 13 }}>{hint}</span>}
      </span>
    </label>
  );
}

export function ColorPicker({ value, onChange, label = 'Colour' }: { value: string; onChange: (hex: string) => void; label?: string }) {
  return (
    <div className="swatches" role="radiogroup" aria-label={label}>
      {LANE_COLORS.map((c) => (
        <button
          key={c.hex}
          type="button"
          role="radio"
          aria-checked={c.hex === value.toUpperCase()}
          aria-label={c.name}
          title={c.name}
          style={{ ['--sw' as string]: c.hex }}
          onClick={() => onChange(c.hex)}
        >
          {c.hex === value.toUpperCase() && <Icon name="check" size="sm" />}
        </button>
      ))}
    </div>
  );
}
