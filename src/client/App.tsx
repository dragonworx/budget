/** Routes, providers and the signed-out / signed-in switch. */
import { PowerSyncContext } from '@powersync/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { Component, type ErrorInfo, type ReactNode, useEffect } from 'react';
import { Route, Switch, useLocation } from 'wouter';
import { LandingIntro } from './brand/Brand.tsx';
import { OfflineBanner } from './app/Shell.tsx';
import { session } from './app/session.ts';
import { useStore } from './lib/store.ts';
import { AdminPage } from './pages/AdminPage.tsx';
import { HomePage } from './pages/HomePage.tsx';
import { InvitePage } from './pages/InvitePage.tsx';
import { SettingsPage } from './pages/SettingsPage.tsx';
import { SignInPage } from './pages/SignInPage.tsx';
import { StreamPage } from './pages/StreamPage.tsx';
import { Button } from './ui/Button.tsx';
import { ConfirmHost } from './ui/confirm.tsx';
import { Empty } from './ui/misc.tsx';
import { Toasts } from './ui/Toasts.tsx';

const queryClient = new QueryClient({
  defaultOptions: { queries: { retry: 1, refetchOnWindowFocus: false, staleTime: 10_000 } },
});

const RETURN_KEY = 'budgie.returnTo';

export function App() {
  return (
    <QueryClientProvider client={queryClient}>
      <ErrorBoundary>
        <Root />
      </ErrorBoundary>
      <Toasts />
      <ConfirmHost />
      <LandingIntro />
    </QueryClientProvider>
  );
}

function Root() {
  const s = useStore(session);
  const [location, navigate] = useLocation();

  // Signed out on a deep link (an invitation): come back to it after signing in.
  useEffect(() => {
    if (s.status === 'signed-out' && location !== '/signin' && location !== '/') {
      try {
        sessionStorage.setItem(RETURN_KEY, location);
      } catch {
        // Ignore.
      }
    }
    if (s.status === 'ready') {
      let back: string | null = null;
      try {
        back = sessionStorage.getItem(RETURN_KEY);
        sessionStorage.removeItem(RETURN_KEY);
      } catch {
        // Ignore.
      }
      if (back && back !== location) navigate(back, { replace: true });
      else if (location === '/signin') navigate('/', { replace: true });
    }
  }, [s.status]);

  if (s.status === 'loading') return null;
  if (s.status === 'signed-out') return <SignInPage />;
  return (
    <PowerSyncContext.Provider value={s.db} key={s.me.user.id}>
      <OfflineBanner />
      <Switch>
        <Route path="/">{() => <HomePage />}</Route>
        <Route path="/s/:id">{(p) => <StreamPage key={p.id} id={p.id} />}</Route>
        <Route path="/settings">{() => <SettingsPage />}</Route>
        <Route path="/admin">{() => <AdminPage />}</Route>
        <Route path="/invite/:token">{(p) => <InvitePage token={p.token} />}</Route>
        <Route path="/signin">{() => <HomePage />}</Route>
        <Route>
          {() => (
            <main className="page narrow">
              <Empty icon="alert" title="Page not found" action={<Button variant="primary" onClick={() => navigate('/')}>Go to your streams</Button>}>
                There's nothing at this address.
              </Empty>
            </main>
          )}
        </Route>
      </Switch>
    </PowerSyncContext.Provider>
  );
}

/** Shows rendering errors on screen (phones have no console) with a way out. */
class ErrorBoundary extends Component<{ children: ReactNode }, { error: Error | null }> {
  override state: { error: Error | null } = { error: null };

  static getDerivedStateFromError(error: Error) {
    return { error };
  }

  override componentDidCatch(error: Error, info: ErrorInfo) {
    console.error('[ui] render failed', error, info.componentStack);
  }

  override render() {
    const e = this.state.error;
    if (!e) return this.props.children;
    return (
      <div className="crash card stack">
        <h1>Something went wrong</h1>
        <p className="muted">This screen hit an unexpected problem. Your data is safe on this device and on the server.</p>
        <pre>{`${e.name}: ${e.message}\n${(e.stack ?? '').split('\n').slice(1, 6).join('\n')}`}</pre>
        <div className="row">
          <Button variant="primary" onClick={() => location.reload()}>
            Reload
          </Button>
          <Button
            onClick={() => {
              this.setState({ error: null });
              history.pushState(null, '', '/');
              dispatchEvent(new PopStateEvent('popstate'));
            }}
          >
            Go to your streams
          </Button>
        </div>
      </div>
    );
  }
}
