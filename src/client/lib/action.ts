/**
 * Runs a save / delete / request from a form: tracks "busy", puts rule
 * violations next to their fields, and reports anything else on screen.
 */
import { useCallback, useRef, useState } from 'react';
import { WriteError } from '../sync/writes.ts';
import { ApiFailure } from './api.ts';
import { notify, reportError } from './notices.ts';

export interface ActionState {
  busy: boolean;
  /** Field (column) → message. */
  fields: Record<string, string>;
  /** A problem that isn't about one field, shown in the form. */
  error: string | null;
}

export function useAction<A extends unknown[], R>(
  fn: (...args: A) => Promise<R>,
  opts: { success?: string; errorTitle?: string } = {},
): ActionState & { run: (...args: A) => Promise<R | undefined>; clear: () => void } {
  const [state, setState] = useState<ActionState>({ busy: false, fields: {}, error: null });
  const fnRef = useRef(fn);
  fnRef.current = fn;
  const optsRef = useRef(opts);
  optsRef.current = opts;
  const busyRef = useRef(false);

  const run = useCallback(async (...args: A): Promise<R | undefined> => {
    if (busyRef.current) return undefined;
    busyRef.current = true;
    setState({ busy: true, fields: {}, error: null });
    try {
      const r = await fnRef.current(...args);
      setState({ busy: false, fields: {}, error: null });
      if (optsRef.current.success) notify({ kind: 'success', message: optsRef.current.success });
      return r;
    } catch (e) {
      if (e instanceof WriteError) {
        const hasFields = Object.keys(e.fields).length > 0;
        setState({ busy: false, fields: e.fields, error: hasFields ? null : e.message });
      } else if (e instanceof ApiFailure && e.status >= 400 && e.status < 500 && e.status !== 401) {
        setState({ busy: false, fields: e.fields ?? {}, error: e.fields ? null : e.message });
      } else {
        setState({ busy: false, fields: {}, error: null });
        reportError(e, optsRef.current.errorTitle ?? "That didn't work");
      }
      return undefined;
    } finally {
      busyRef.current = false;
    }
  }, []);

  const clear = useCallback(() => setState((s) => ({ ...s, fields: {}, error: null })), []);
  return { ...state, run, clear };
}
