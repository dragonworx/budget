/**
 * Sign in with Google (Identity Services). Popup mode normally; redirect
 * mode where popups can't report back (other apps' in-app browsers and the
 * installed app). Development servers also offer a one-click sign-in.
 */
import { useEffect, useRef, useState } from 'react';
import type { MeDTO } from '../../shared/types.ts';
import { StackedLockup } from '../brand/Brand.tsx';
import { authConfig, devSignIn, session, signedIn } from '../app/session.ts';
import { ApiFailure, api } from '../lib/api.ts';
import { messageOf } from '../lib/notices.ts';
import { useStore } from '../lib/store.ts';
import { Button } from '../ui/Button.tsx';
import { Callout } from '../ui/misc.tsx';

interface GisId {
  initialize(o: Record<string, unknown>): void;
  renderButton(el: HTMLElement, o: Record<string, unknown>): void;
  disableAutoSelect(): void;
}
declare global {
  interface Window {
    google?: { accounts?: { id?: GisId } };
  }
}

let gisLoading: Promise<GisId> | null = null;

function loadGis(): Promise<GisId> {
  const ready = window.google?.accounts?.id;
  if (ready) return Promise.resolve(ready);
  gisLoading ??= new Promise<GisId>((resolve, reject) => {
    const s = document.createElement('script');
    s.src = 'https://accounts.google.com/gsi/client';
    s.async = true;
    s.dataset.optional = '1';
    s.onload = () => {
      const id = window.google?.accounts?.id;
      if (id) resolve(id);
      else reject(new Error('Google sign-in failed to start'));
    };
    s.onerror = () => {
      gisLoading = null;
      reject(new Error("Google sign-in couldn't load. Check your connection, or turn off content blockers for this site."));
    };
    document.head.appendChild(s);
  });
  return gisLoading;
}

const UA = navigator.userAgent;
/** Other apps' embedded browsers, where Google sign-in popups can't report back. */
export const IN_APP_BROWSER =
  /FBAN|FBAV|FB_IAB|Instagram|Line\/|WhatsApp|Snapchat|LinkedInApp|Twitter|MicroMessenger|GSA\/|\bwv\)|; wv\)|GoogleApp/i.test(UA) ||
  (/iPhone|iPad|iPod/.test(UA) && !/Safari\//.test(UA));

function standalone(): boolean {
  try {
    return (navigator as Navigator & { standalone?: boolean }).standalone === true || window.matchMedia('(display-mode: standalone)').matches;
  } catch {
    return false;
  }
}

const ERRORS: Record<string, string> = {
  google_csrf: 'Sign-in was interrupted. Please try again.',
  google_failed: 'Google sign-in failed. Please try again.',
};

export function SignInPage() {
  const config = useStore(authConfig);
  const s = useStore(session);
  const [error, setError] = useState<string | null>(() => {
    const q = new URLSearchParams(location.search);
    const code = q.get('error');
    if (!code) return null;
    return q.get('message') ?? ERRORS[code] ?? 'Sign-in failed. Please try again.';
  });
  const [busy, setBusy] = useState(false);
  const button = useRef<HTMLDivElement>(null);
  const expired = s.status === 'signed-out' && s.reason === 'expired' ? s.message : null;

  useEffect(() => {
    // Clean the error from the address bar so a reload doesn't repeat it.
    if (location.search.includes('error=')) history.replaceState(null, '', location.pathname);
  }, []);

  useEffect(() => {
    const clientId = config?.googleClientId;
    const el = button.current;
    if (!clientId || !el) return;
    let cancelled = false;
    const redirect = IN_APP_BROWSER || standalone();
    loadGis()
      .then((gis) => {
        if (cancelled) return;
        gis.initialize(
          redirect
            ? { client_id: clientId, ux_mode: 'redirect', login_uri: `${location.origin}/api/auth/google/redirect` }
            : {
                client_id: clientId,
                ux_mode: 'popup',
                use_fedcm_for_prompt: true,
                use_fedcm_for_button: true,
                callback: (r: { credential?: string }) => {
                  if (!r.credential) return;
                  setBusy(true);
                  setError(null);
                  api
                    .post<MeDTO>('/api/auth/google', { credential: r.credential })
                    .then((me) => signedIn(me))
                    .catch((e: unknown) => setError(e instanceof ApiFailure ? e.message : messageOf(e)))
                    .finally(() => setBusy(false));
                },
              },
        );
        const width = Math.min(400, Math.max(240, Math.round(el.getBoundingClientRect().width || 300)));
        el.replaceChildren();
        gis.renderButton(el, { type: 'standard', theme: 'filled_black', size: 'large', shape: 'pill', text: 'signin_with', width });
      })
      .catch((e: unknown) => !cancelled && setError(messageOf(e)));
    return () => {
      cancelled = true;
    };
  }, [config?.googleClientId]);

  const dev = async () => {
    setBusy(true);
    setError(null);
    try {
      await devSignIn();
    } catch (e) {
      setError(messageOf(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <main className="signin">
      <div className="panel">
        <StackedLockup width={Math.min(260, window.innerWidth * 0.7)} />
        <p className="muted" style={{ maxWidth: 340 }}>
          Plan each account's balance over time: income, bills and spending, once or repeating, shared with the people you budget with.
        </p>
        {expired && <Callout tone="warning">{expired}</Callout>}
        {error && <Callout tone="danger">{error}</Callout>}
        {IN_APP_BROWSER && (
          <Callout tone="warning">
            You're in another app's built-in browser. If signing in doesn't work, open this page in Safari or Chrome.
          </Callout>
        )}
        {config === null ? (
          <Callout tone="warning">Can't reach the server. Check your connection, then reload.</Callout>
        ) : config.googleClientId ? (
          <div className="gsi" ref={button} aria-busy={busy}>
            <span className="spinner" aria-label="Loading Google sign-in" />
          </div>
        ) : (
          !config.devLogin && <Callout tone="danger">Google sign-in isn't configured on this server (GOOGLE_CLIENT_ID).</Callout>
        )}
        {config?.devLogin && (
          <Button variant={config.googleClientId ? 'secondary' : 'primary'} size="lg" block busy={busy} onClick={() => void dev()} icon="user">
            Continue as the developer
          </Button>
        )}
        {config?.devLogin && <p className="fine">Development mode: Google sign-in is optional on this server.</p>}
        <p className="fine">Budgie {config?.version ?? ''}</p>
      </div>
    </main>
  );
}
