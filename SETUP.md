# NICU app → Supabase: setup steps

Files:
- `schema.sql`: tables, security rules (RLS), audit log, realtime
- `nicu-app.html`: the updated app (same screens; data now lives on the server)

## 1. Create the project
1. supabase.com → **New project** (org "Main").
2. Name: `nicu-smouha`. Region: **Frankfurt (eu-central-1)**, the closest to Egypt.
3. Use a strong database password and keep it somewhere safe.

## 2. Create the tables
1. Open the project → **SQL Editor** → New query.
2. Paste all of `schema.sql` → **Run**. You should see "Success. No rows returned".

## 3. Login settings
**Authentication → Sign In / Providers → Email**:
- Leave **Confirm email** turned ON.
- Minimum password length: 10 or more.
- Later, once all staff have accounts, you can turn off **Allow new users to sign up**.
  New accounts can't see anything until an admin approves them anyway.

## 4. Put the keys in the app
**Project Settings → API Keys** (or "Connect"): copy the **Project URL** and the **anon / publishable** key.
Open `nicu-app.html` in a text editor. At the top of the `<script>` you'll find:

```js
const SUPABASE_URL = 'https://YOUR-PROJECT-REF.supabase.co';
const SUPABASE_ANON_KEY = 'YOUR-ANON-PUBLIC-KEY';
```
Replace them with your values. ⚠️ **Never** put the `service_role` / secret key in the app.

## 5. Make yourself admin
1. Open the app → "Create an account" → sign up → confirm the email.
2. In the **SQL Editor** run (with your email):
```sql
update public.profiles
set role = 'admin', approved = true
where id = (select id from auth.users where email = 'YOUR-EMAIL@example.com');
```
3. Sign in. Under **⚙️ Account & Alerts → Staff Accounts** you approve each doctor/pharmacist and choose their role.

> The admin role can see everything and approve accounts, but cannot accept medication orders.
> If you are also a doctor, use a separate doctor account to accept orders.

## 6. Hosting
Put `nicu-app.html` on an **https** host (Netlify Drop, Vercel, GitHub Pages; rename it `index.html`).
Phone notifications only work over https.

## 7. Old data on phones
If a phone has patients from the old version, after sign-in a message appears.
Open **⚙️ Account & Alerts → Upload them to the server**.
Files whose MRN already exists are skipped. The old version's sample patient ("Baby of Amina") will also be uploaded, so archive or ignore it.
Imported medication orders are recorded under the account that uploaded them; if that account isn't a doctor, they come in as Pending.

## What the server enforces (even if someone edits the app)
- Without an approved account, nobody can read or write anything.
- Only a **doctor** account can accept a medication order. The name and time come from the account.
- Any dose / route / frequency / weight change by a non-doctor sends the order back to **Pending**.
- Nothing can be deleted from the app (only Stop / Discharge / Died).
- Every change is recorded in `audit_log` (who, when, before and after). Only an admin can read it.

## Notes before using with real patients
- **Free plan**: the project pauses after a week with no activity and has no daily backups. For real clinical use you need the **Pro** plan (check the current price on supabase.com/pricing).
- This is health data. Get approval from the hospital administration / IT before storing it on a server outside the hospital, and check the requirements of the Personal Data Protection Law (151/2020).
- Phone notifications show the patient's name on the lock screen. If you'd rather avoid that, I can make the notification text generic.
- Alarms only arrive while the app is open (as before). Real push with the app closed is the next step (service worker + Web Push).
