// accept-invite: turns a one-time invite link into an approved staff account.
// Public (no JWT): the invite token itself is the permission. Each token works once,
// within its expiry, and the role comes from the invite, never from the request.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

// Username accounts get an internal address that never receives mail
export const USERNAME_DOMAIN = "staff.nicu-smouha.vercel.app";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const USERNAME = /^[a-z0-9._-]{3,30}$/;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  let b: Record<string, unknown>;
  try { b = await req.json(); } catch { return json({ error: "Invalid request" }, 400); }
  const s = (k: string, max = 80) => String(b[k] ?? "").trim().slice(0, max);
  const token = s("token", 40);
  const first = s("first_name"), last = s("last_name"), position = s("position");
  const gender = s("gender", 10);
  const username = s("username", 30).toLowerCase();
  const password = String(b.password ?? "");

  if (!UUID.test(token)) return json({ error: "This invite link is not valid." }, 400);
  if (!first || !last) return json({ error: "Enter your first and last name." }, 400);
  if (!position) return json({ error: "Choose your position." }, 400);
  if (gender !== "female" && gender !== "male") return json({ error: "Choose a gender." }, 400);
  if (!USERNAME.test(username)) return json({ error: "Username: 3–30 letters, numbers, dot, dash or underscore." }, 400);
  if (password.length < 8 || password.length > 72) return json({ error: "Password must be at least 8 characters." }, 400);

  // Username taken?
  const { data: taken } = await db.from("profiles").select("id").ilike("username", username).maybeSingle();
  if (taken) return json({ error: "This username is taken. Choose another one." }, 409);

  // Claim the invite first, so the same link can't create two accounts
  const now = new Date().toISOString();
  const { data: inv, error: claimErr } = await db.from("invites")
    .update({ used_at: now })
    .eq("token", token).is("used_at", null).is("revoked_at", null).gt("expires_at", now)
    .select("id, role, is_admin, departments").maybeSingle();
  if (claimErr) return json({ error: "Could not check the invite. Try again." }, 500);
  if (!inv) return json({ error: "This invite link was already used or has expired. Ask an admin for a new one." }, 410);

  const release = () => db.from("invites").update({ used_at: null }).eq("id", inv.id);

  const { data: created, error: userErr } = await db.auth.admin.createUser({
    email: `${username}@${USERNAME_DOMAIN}`,
    password,
    email_confirm: true,
    user_metadata: { first_name: first, last_name: last, full_name: `${first} ${last}` },
  });
  if (userErr || !created?.user) {
    await release();
    const msg = /already/i.test(userErr?.message ?? "") ? "This username is taken. Choose another one." : "Could not create the account. Try again.";
    return json({ error: msg }, 400);
  }

  const uid = created.user.id;
  const { error: profErr } = await db.from("profiles").update({
    first_name: first, last_name: last, full_name: `${first} ${last}`,
    position, gender, username, role: inv.role, is_admin: inv.is_admin === true, approved: true,
    departments: Array.isArray(inv.departments) && inv.departments.length ? inv.departments : ["nicu"],
  }).eq("id", uid);
  if (profErr) {
    await db.auth.admin.deleteUser(uid);
    await release();
    return json({ error: "Could not save your details. Try again." }, 500);
  }
  await db.from("invites").update({ used_by: uid }).eq("id", inv.id);
  return json({ ok: true, username });
});
