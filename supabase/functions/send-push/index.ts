// send-push: delivers NICU alarms as Web Push notifications to every subscribed
// phone except the one that raised it, and repeats them (every ~60 s, max 5)
// until someone acknowledges. Called by the alarms_push DB trigger (first push)
// and by the nicu-alarm-repeat cron job (repeats).
// The request body is not trusted: what to send is decided by claim_alarm_pushes().
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const db = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    },
  });

async function ensureKeys() {
  let { data } = await db.from("push_keys").select("public_key, private_key").eq("id", 1).maybeSingle();
  if (!data) {
    const k = webpush.generateVAPIDKeys();
    await db.from("push_keys").upsert(
      { id: 1, public_key: k.publicKey, private_key: k.privateKey },
      { onConflict: "id", ignoreDuplicates: true },
    );
    ({ data } = await db.from("push_keys").select("public_key, private_key").eq("id", 1).maybeSingle());
  }
  if (!data) throw new Error("Could not create push keys");
  // Apple rejects VAPID tokens whose subject is not a real https:/mailto: contact (403 BadJwtToken)
  webpush.setVapidDetails("https://nicu-smouha.vercel.app", data.public_key, data.private_key);
  return data;
}

type Alarm = { id: string; message: string; origin_endpoint: string | null; push_count: number; department: string | null };
type Sub = { id: string; endpoint: string; p256dh: string; auth: string; depts: string[] };

// One notification per phone per run, even if several alarms are open (avoids a flood of pushes).
async function pushBatch(alarms: Alarm[], subs: Sub[]) {
  let sent = 0, removed = 0, failed = 0;
  await Promise.all(subs.map(async (s) => {
    // only this phone's departments ring
    const mine = alarms.filter((a) => a.origin_endpoint !== s.endpoint && (!a.department || s.depts.includes(a.department)));
    if (mine.length === 0) return;
    const top = mine[0];
    const n = Math.max(...mine.map((a) => a.push_count));
    const payload = JSON.stringify({
      title: n > 1 ? `🚨 Team alarm — not acknowledged (${n}/5)` : "🚨 Team alarm",
      body: top.message + (mine.length > 1 ? `\n+${mine.length - 1} more open alarm(s)` : "") +
        "\nOpen the app and tap Acknowledge.",
      alarmId: top.id,
      tag: `nicu-${top.id}-${n}`,
    });
    try {
      await webpush.sendNotification(
        { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
        payload,
        { TTL: 300, urgency: "high" },
      );
      sent++;
    } catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) {
        await db.from("push_subscriptions").delete().eq("id", s.id);
        removed++;
      } else {
        failed++;
        console.error("push failed", code, (e as { body?: string }).body ?? (e as Error).message, s.endpoint.slice(0, 40));
      }
    }
  }));
  return { alarms: alarms.length, sent, removed, failed };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return json({ ok: true });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);

  let body: { alarm_id?: string; action?: string } = {};
  try { body = await req.json(); } catch { /* empty body */ }

  try {
    await ensureKeys();
    if (body.action === "init") return json({ ok: true });
    if (body.action !== "repeat" && !body.alarm_id) return json({ error: "alarm_id required" }, 400);

    const { data: alarms, error: claimErr } = await db.rpc("claim_alarm_pushes", {
      p_alarm_id: body.action === "repeat" ? null : body.alarm_id,
    });
    if (claimErr) throw claimErr;
    if (!alarms || alarms.length === 0) return json({ ok: true, skipped: true });

    const { data: rows, error } = await db.from("push_subscriptions").select("id, endpoint, p256dh, auth, user_id");
    if (error) throw error;
    const ids = [...new Set((rows ?? []).map((r) => r.user_id).filter(Boolean))];
    const { data: profs, error: pErr } = ids.length
      ? await db.from("profiles").select("id, departments, approved, removed_at").in("id", ids)
      : { data: [], error: null };
    if (pErr) throw pErr;
    const deptsOf = new Map((profs ?? []).filter((p) => p.approved && !p.removed_at).map((p) => [p.id, [...(p.departments ?? [])]]));
    // temporary access granted by an admin also rings
    const { data: grants } = ids.length
      ? await db.from("dept_grants").select("user_id, department").in("user_id", ids).gt("expires_at", new Date().toISOString())
      : { data: [] };
    for (const g of grants ?? []) deptsOf.get(g.user_id)?.push(g.department);
    const subs: Sub[] = (rows ?? []).filter((r) => deptsOf.has(r.user_id))
      .map((r) => ({ id: r.id, endpoint: r.endpoint, p256dh: r.p256dh, auth: r.auth, depts: deptsOf.get(r.user_id) as string[] }));

    return json({ ok: true, ...(await pushBatch(alarms as Alarm[], subs)) });
  } catch (e) {
    console.error(e);
    return json({ error: (e as Error).message }, 500);
  }
});
