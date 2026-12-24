# Database backup and restore

Production is the Supabase project `wzcmhowowoyeldfqzkeh`. This page is the procedure for taking
a copy of it and for getting it back.

This repository is public. A dump contains student names, emails, phone numbers and payment
records: never commit one, never attach one to an issue or pull request, and never upload one as
a GitHub Actions artifact.

## What is backed up, and by whom

| Data                                     | Where it lives                | Backup                                                                                    |
| ---------------------------------------- | ----------------------------- | ----------------------------------------------------------------------------------------- |
| Tables, functions, policies, auth users  | Supabase Postgres             | Supabase's own backups (Dashboard → Database → Backups; how far back depends on the plan) |
| Question images, banners, avatars, icons | Supabase Storage buckets      | **Not** included in database backups. Copy the buckets separately (see below)             |
| Schema history                           | `supabase/migrations/` in git | Git                                                                                       |
| Edge Function code                       | `supabase/functions/` in git  | Git. Their secrets live only in the Supabase dashboard                                    |

Check the Backups page once and note here how many days the current plan keeps. If the plan
keeps none, the manual dump below is the only backup.

## Take a manual backup

Do this before any migration that drops or rewrites data, and on a regular schedule if the plan
has no point-in-time recovery. The connection string is Dashboard → Project Settings → Database
→ Connection string (URI, session mode).

```bash
export SUPABASE_DB_URL='postgresql://postgres.<ref>:<password>@<host>:5432/postgres'
mkdir -p ~/practicekoro-backups/$(date +%F) && cd ~/practicekoro-backups/$(date +%F)

supabase db dump --db-url "$SUPABASE_DB_URL" --role-only -f roles.sql
supabase db dump --db-url "$SUPABASE_DB_URL" -f schema.sql
supabase db dump --db-url "$SUPABASE_DB_URL" --data-only --use-copy -f data.sql
```

Keep the folder outside the repository, on an encrypted disk. `data.sql` should be tens of
megabytes; a file of a few kilobytes means the dump failed.

Storage: download each bucket from Dashboard → Storage, or with the Storage CLI, into the same
dated folder.

## Restore

Restore into a **new** Supabase project first and check it there. Restoring over production is
the last step, not the first.

1. Create a new project in the same region and copy its connection string into `NEW_DB_URL`.
2. Load the dump:

   ```bash
   psql --single-transaction --variable ON_ERROR_STOP=1 \
     --file roles.sql \
     --file schema.sql \
     --command 'SET session_replication_role = replica' \
     --file data.sql \
     --dbname "$NEW_DB_URL"
   ```

3. **Put the privileges back.** A restore creates every table and function with Supabase's
   default grants, which give `anon` and `authenticated` full access; the revocations this
   project depends on are lost. This happened on 30 October 2026 and
   `supabase/migrations/20261030090000_restore_backup_privileges.sql` is the repair. Run that
   file, then every migration dated after it that contains `REVOKE` or `GRANT`.
4. Run the security assertions against the restored database and do not go further until both
   print only `true` values:

   ```bash
   psql "$NEW_DB_URL" -f supabase/tests/rls_security.sql
   psql "$NEW_DB_URL" -f supabase/tests/function_security.sql
   ```

5. Upload the Storage buckets, redeploy the Edge Functions (`supabase functions deploy`) and set
   their secrets again in the dashboard.
6. Point the apps at the restored project: `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` for
   the two web apps, the same values in the mobile build, then rebuild and deploy. Update the
   `SUPABASE_DB_URL` secret in GitHub so migrations and assertions run against the new database.
7. Sign in as a student and as an admin, start and submit one test, and open one paid plan's
   checkout page before telling anyone it is back.

## Restoring a single table or a few rows

Do not restore the whole database for one mistake. Load the dump into a scratch project as
above, then copy the rows across with `\copy` or an `INSERT ... SELECT` over `postgres_fdw`.
