---
name: wizard
description: Fill backend/.env and frontend/.env.local for local development by running scripts/env-wizard.ps1 in the user's terminal. Use when the user asks to set up, populate or fix the env files, or types /wizard.
---

# Env wizard

Fills `backend/.env` and `frontend/.env.local` from their `.example` templates with
`scripts/env-wizard.ps1`. The user types every secret into their own terminal, so the
values never pass through the chat.

Most people running this are setting Basar up on a fresh fork, with brand-new free Supabase
and Clerk accounts and **no project yet**. The wizard walks them through creating one.

## What the script does

1. **Supabase**: explains each step and opens the page in the browser:
   - The projects page, to create a new project. It reminds them to save the DB password.
   - They copy the **Project URL** from Project Overview.
   - It opens `.../project/<ref>/settings/api-keys`, where they reveal the secret key
     (`sb_secret_...`) or create one if none exists.
   - If the Supabase CLI is already logged in with projects, it fetches the URL and key itself.
2. **Clerk**: opens the API Keys page (`dashboard.clerk.com/last-active?path=api-keys`). They
   create an application if needed, then paste the publishable key (`pk_...`) and the secret key
   (`sk_...`). `CLERK_ISSUER` comes from the publishable key, so there's no question for it.
3. **Admin email**: optional; it goes into `ADMIN_EMAILS`.
4. Writes the shared values into both files. Pressing Enter at a prompt keeps the current value.
   Template defaults stay as they are (`CLERK_AUTHORIZED_PARTIES`, `CORS_ORIGINS`,
   `STORAGE_BUCKET`, API URLs).
5. Then offers the rest of the setup. Each step is optional ([Y/n]):
   - **Clerk admin claim**: opens Configure > Sessions so they can paste
     `{ "email": "{{user.primary_email_address}}" }` and Save.
   - **Database tables**: `supabase login` (only if not logged in), then
     `supabase link --project-ref <ref>` (they type the DB password), then `supabase db push --remote`.
     The migrations also create the `brand-assets` bucket.
     **Supabase CLI 3.x targets the local stack by default**, so a plain `supabase db push` or
     `migration list` never reaches the hosted project. Always pass `--remote`.
     Check with `supabase migration list --remote`: every row needs a Remote value.
   - **Start the app**: `make down` then `make up`, after checking that make and Docker are available.
     The app runs at http://localhost:3001.

Flags: `-NoBrowser` prints the links instead of opening them, `-Manual` skips the
Supabase CLI lookup, and `-SkipSetup` stops after the env files.

Windows prerequisites: Docker Desktop needs Virtual Machine Platform + WSL enabled. That means
running `dism.exe /online /enable-feature ...` in an admin PowerShell and restarting Windows,
which only the user can do. `make` comes from `winget install ezwinports.make`; the Makefile
uses Git Bash as its shell on Windows.

## Steps

1. Start the wizard in a terminal tab the user can see and type into, then bring it into view:
   - `run_in_terminal` with `command`:
     `powershell -ExecutionPolicy Bypass -File scripts\env-wizard.ps1`,
     `cwd` = the repo root, `title` = `env wizard`.
   - `show_pane` with `pane: "terminal"` and the returned `tab_id`.
   Don't run it through the Bash/PowerShell tools: it prompts for input, and those can't answer.
2. Tell the user, in their language, that **they** do the clicking in the browser. The wizard opens
   each page when they press Enter and tells them what to copy. Pasted secrets stay hidden, and
   that's expected.
3. **Never ask the user to paste a key or token into the chat**, never run
   `supabase projects api-keys --reveal` yourself, and never create tokens or copy keys from
   the dashboards for them.
4. Once the user says it's done, use `read_terminal` to confirm the tab printed
   `Done. Both env files are filled in.`. Then check the files without printing values, by
   listing only the key names whose value is empty or still looks like a placeholder:

   ```bash
   grep -nE '=(.*(<|xxx|your-|example\.com).*)?$' backend/.env frontend/.env.local | cut -d= -f1
   ```

   Report which keys are filled and which still need values. Never echo the values themselves.
5. `supabase login` hangs silently in the Claude app's terminal tabs because they carry AI-agent
   env vars. The script detects this and tells the user to log in from their own terminal first.
   For the setup steps, it's best to have the user run the wizard from a VS Code or Windows
   terminal. Pressing Enter keeps the env values already filled in.

## Troubleshooting

- Supabase's "Select an organization" list is empty: the account has no organization or project
  yet. Create a new project first; that also creates the organization.
- The secret-keys list is empty: create a new secret key on the API Keys page.
- Clerk key environments differ (test vs live): the script warns about this. Use the pair from the
  same Clerk application.
