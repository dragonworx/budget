/**
 * The boot progress card in index.html (window.budgetLoader). It shows
 * before any app code loads, so failures during startup are visible on
 * phones too.
 */
export type LoaderStage = 'app' | 'fonts' | 'session' | 'database' | 'sync' | 'frame';

interface BudgetLoader {
  stage(k: LoaderStage, label?: string): BudgetLoader;
  progress(k: LoaderStage, fraction: number | null, label?: string): BudgetLoader;
  done(k?: LoaderStage): BudgetLoader;
  skip(k: LoaderStage): BudgetLoader;
  error(message: string): void;
  finish(): void;
  readonly finished: boolean;
  readonly failed: boolean;
}

declare global {
  interface Window {
    budgetLoader?: BudgetLoader;
  }
}

const noop: BudgetLoader = {
  stage: () => noop,
  progress: () => noop,
  done: () => noop,
  skip: () => noop,
  error: () => {},
  finish: () => {},
  finished: true,
  failed: false,
};

export const loader = (): BudgetLoader => window.budgetLoader ?? noop;

/** Resolves once the loader card has faded out (immediately when it already has). */
export function loaderGone(): Promise<void> {
  if (!window.budgetLoader || !document.getElementById('bl')) return Promise.resolve();
  return new Promise((resolve) => window.addEventListener('budgie-loader-out', () => resolve(), { once: true }));
}
