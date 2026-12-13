/**
 * Startup: styles and fonts, theme, then who is signed in and their data,
 * while the boot loader in index.html reports progress. The landing intro
 * plays as the loader fades.
 */
import './lib/zod-setup.ts';
import './styles/app.css';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { App } from './App.tsx';
import { armIntro, playIntro } from './brand/Brand.tsx';
import { loadFonts } from './app/fonts.ts';
import { trackHistory } from './app/history.ts';
import { loader } from './app/loader.ts';
import { boot } from './app/session.ts';
import { startTheme } from './app/theme.ts';
import { captureGlobalErrors, messageOf } from './lib/notices.ts';

async function start(): Promise<void> {
  loader().done('app');
  trackHistory();
  startTheme();
  captureGlobalErrors();

  loader().stage('fonts');
  try {
    await Promise.race([loadFonts(), new Promise((r) => setTimeout(r, 1500))]);
  } finally {
    loader().done('fonts');
  }

  armIntro();
  window.addEventListener('budgie-loader-out', playIntro, { once: true });

  const root = document.getElementById('root');
  if (!root) throw new Error('The page is missing its root element');
  createRoot(root).render(
    <StrictMode>
      <App />
    </StrictMode>,
  );

  await boot();
  loader().stage('frame');
  requestAnimationFrame(() => requestAnimationFrame(() => loader().finish()));
}

start().catch((e: unknown) => {
  console.error('[boot]', e);
  loader().error(`Budgie couldn't start: ${messageOf(e)}`);
});
