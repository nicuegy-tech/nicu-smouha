# NICU Clinical Workflow — Smouha University Hospital

Single-page app (`index.html`) backed by Supabase (auth, RLS, realtime).

- Database schema: `supabase/migrations/20261206000000_init.sql`
- Setup steps: `SETUP.md`
- Hosted on Vercel as a static site.

Only the public anon/publishable Supabase key is in `index.html`; access is enforced by Row Level Security.
