# Roadmap

Budgie 2 is a rewrite of the Flutter + Dart version (still on `main` until this
branch merges) on Bun, React, TypeScript, Postgres and PowerSync. The Flutter
code is gone from this branch; to read it, use `git show main:<path>`, for
example `git show main:client/lib/features/loans/loan_form.dart`.

## Phase 1: the core, offline-first (this branch)

Done:

- **Streams**: create, rename, colour, starting balance and date, low-balance
  alert, reorder, share (can edit or can view) by invite link, change or remove
  people's access.
- **Transactions**: money in or out, transfers between streams (including
  other people's), and balance syncs that pin a day's closing balance.
  Repeats: daily, weekly (on chosen weekdays), monthly (on chosen days), yearly,
  every *n* of those, ending never, on a date or after a number of times. Change or skip one occurrence, change or delete
  "from this date on", undo.
- **Categories**: two levels per stream, colours, hide, reorder.
- **Loans**: a stream can hold one loan, a drawdown whose terms the balance
  walk charges interest on: reducing balance (daily accrual, charged monthly or
  on repayment dates, on a chosen day) or flat, rate periods (fixed, variable,
  interest-only), and an offset account (one of your streams whose balance
  above its alert threshold reduces the interest). A summary shows what is
  owed, the minimum repayment, interest, the payoff date and what the offset
  saves, and can set up repayments or end them at the payoff. Interest shows
  as its own rows in the activity list and bands on the chart.
- **Timeline and chart**: virtualised activity list (tens of thousands of
  rows); balance chart that keeps its zoom while you pan in any direction,
  with each transaction drawn as a band under the line (syncs first) and
  financial year and quarter rows; periods (daily, weekly, monthly,
  quarterly, financial year, yearly, all time or custom dates) with previous
  and next, remembered on each device; search.
- **Sync**: each device keeps a local SQLite copy (PowerSync); reads are local,
  writes queue offline and upload as whole transactions, which the server
  validates and applies all-or-nothing. Refused changes are shown on screen and
  rolled back on the device. Live sync status in the header.
- **Accounts**: Google sign-in, multiple people with their own data
  (multi-tenant), administrators, allow-list, open sign-up switch, developer
  sign-in in development only.
- **Backup and restore**: download your own streams or (administrators)
  everything as JSON; restore replaces rather than merges and keeps a
  server-side copy of what it replaced. A full restore also makes every device
  discard changes it made offline before the restore.
- **Look and feel**: Budgie's logo, colours and start-up screen; dark and light
  themes; mobile and desktop layouts.
- **Production**: Docker images, Compose stack, CI deploy with tests, database
  snapshots before each deploy ([deploy.md](deploy.md)).

## Phase 2: the rest of the Flutter version's planning tools

These were in the Flutter version and are not ported yet. In rough order of value:

1. **Goal planner and scenarios**. "Reach a balance": fill in what you know
   (amount, start, end, count, frequency, target balance) and it works out the
   rest. Save a plan as a what-if scenario, shown as a ghost line on the chart to
   compare with reality, and load it back later. Never edits real transactions.
   Old code: `client/lib/features/planning`, `server/lib/api/goal.dart`,
   `solve.dart`, `scenarios.dart`.
2. **Variables and formulas** (old specs 010, 012). Named values such as `$rent`
   that amounts can use in formulas; changing a variable updates every amount
   that uses it, with a manager listing where each is used.
   Old code: `server/packages/budget_formula`, `client/lib/features/variables`.
3. **Category charts**: pie and bar charts of category totals for the selected range.
   Old code: `client/lib/features/timeline/category_charts_sheet.dart`.
4. **Paste import**: paste a JSON list of transactions (dates relative to the
   selected day), preview, import, undo.
   Old code: `client/lib/features/events/import_dialog.dart`.
5. **"Trim from here"**: end a repeating series on a chosen occurrence, from the
   chart. (Today "Delete… → this and all later ones" ends it the day before.)

Each needs its columns in the schema and sync rules, the engine in `src/shared`
(so device and server agree), upload validation, and backup support.

## Phase 3: polish and operations

- **Open offline**: a service worker for the app shell, so the app also starts
  with no connection (today the data is offline but a reload needs the server)
  and can be installed as an app.
- **Browser tests in CI**: Playwright against the production Compose stack
  (developer sign-in, editing, offline then online, restore).
- **Personal restores and offline edits**: a full restore makes devices drop
  changes they made offline before it, but restoring your own backup does not:
  an edit still waiting on another device (yours, or someone you share with)
  is applied on top of the restored data when that device reconnects, if the
  row it changes was restored. A generation number per stream, bumped by
  restores and checked on upload, would close this.
- **Least privilege**: the app connects to Postgres as its own non-superuser role.
- **Smaller first load**: the main bundle is about 1 MB (290 KB compressed);
  load admin, settings and the editors on demand.
- **Monitoring**: an uptime check on `/api/health`, and an alert when devices'
  changes are refused (`rejected_writes`).
