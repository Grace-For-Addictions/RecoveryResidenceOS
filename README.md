# RecoveryResidenceOS — Grace House

The Grace House operational system inside RecoveryOS / VRCC: resident experience, staff
operations, document infrastructure, and compliance evidence engine for
Grace For Addictions' women-focused recovery residence in Des Moines, Iowa
(preparing for NARR Level II certification).

## Architecture

- **Frontend:** React 19 · TypeScript · Vite · Tailwind CSS · React Router
- **Backend:** Supabase (PostgreSQL 17, Auth, RLS) — extends the existing
  `gfa_residence` schema and `gfa_ui.participant_profiles` identity spine;
  no parallel residence subsystem
- **Deploy target:** Cloudflare Pages

## The policy engine is the source of truth

Every binding value (curfew, fees, contacts, visitor rules) lives in
`gfa_residence.policies` / `policy_versions` as versioned, immutable-once-active
records. UI copy and workflow logic consume policy values — nothing is hand-copied.
Key locked policies:

- **GH-CURFEW-001 v2.0** — phase-based curfew with a hard midnight ceiling,
  enforced by a database trigger *and* a build-time validator
- **GH-FEES-001 v1.0** — $175/wk shared · $200/wk private ($650/$700 monthly
  prepaid in full); deposit/refund pending decision GH-D004
- **GH-MOUD-001** — prescribed medication is never a violation, never a positive
  screen, never a privilege reduction (enforced at the database level)

Open items live in `gfa_residence.decision_register` (GH-D003, GH-D004, GH-D013,
GH-D015) and render as labeled placeholders — never invented facts.

## Commands

```bash
npm run dev        # local dev server
npm run validate   # curfew / consistency / certification-language / language audits
npm run lint       # eslint
npm run build      # tsc + vite production build
npm run check      # all of the above
```

Copy `.env.example` to `.env` for local development (publishable values only).

## Deployment (Cloudflare)

The app ships as a Cloudflare Workers static-assets site (`wrangler.jsonc`, SPA
routing enabled). Two ways to deploy:

1. **Git-connected (recommended):** create a Workers project in the Cloudflare
   dashboard connected to this repo — build command `npm run build`, assets
   directory `dist`, and set `VITE_SUPABASE_URL` / `VITE_SUPABASE_ANON_KEY`
   as build variables.
2. **CLI:** `npm run deploy` (runs the full quality gate, then
   `wrangler deploy`; requires `CLOUDFLARE_API_TOKEN` with Workers write
   access).

Sign-in uses Supabase Auth (password or emailed magic link); accounts are
created by invitation during onboarding. All app routes sit behind a session,
and Row Level Security remains the real authorization boundary.

## CI

- **`.github/workflows/db-tests.yml`** — on any change under `supabase/`: applies
  every migration to a throwaway Postgres 17, re-applies the newest one to prove
  it is re-runnable, and runs `supabase/tests/*.sql` (RLS isolation, consent
  gates, 42 CFR Part 2 disclosure rules, handoff/crisis invariants). Each test
  rolls itself back; no secrets and no Supabase project involved. Run locally
  with `TEST_DATABASE_URL=postgresql://postgres@localhost/postgres bash scripts/test-db.sh`.
  `supabase/tests/fixtures/` holds test-only stand-ins for objects that exist
  only in the live database — never apply them to a real project.
- **`.github/workflows/ci.yml`** — on every push/PR: the Grace House release
  validators (curfew ceiling, value consistency, certification language,
  prohibited language), eslint, TypeScript, and the production build.
- **`.github/workflows/db-migrations.yml`** — when files in
  `supabase/migrations/` change on `main`: applies pending migrations to the
  live project via `scripts/apply-migrations.sh`. Versions already recorded in
  `supabase_migrations.schema_migrations` are skipped, so the job is
  idempotent. Requires the `SUPABASE_DB_URL` repository secret (session-pooler
  connection string with the database password). Migration filenames match the
  versions recorded in the live database.

## Documentation

- [`docs/GRACE_HOUSE_AUDIT_AND_INTEGRATION_PLAN.md`](docs/GRACE_HOUSE_AUDIT_AND_INTEGRATION_PLAN.md)
  — the repository/schema audit, gap analysis, role matrices, RLS plan, and gate sequence
- `supabase/migrations/` — additive migrations applied to the live instance
  (policy engine → documents/signatures → residence operations → hardening)
