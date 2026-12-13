/**
 * Zod in the browser: no generated code. Its faster validators are built with `new Function`,
 * which the Content-Security-Policy forbids; even zod's check for that support is reported as
 * a violation. Imported first by main.tsx, before anything validates.
 */
import { z } from 'zod';

z.config({ jitless: true });
