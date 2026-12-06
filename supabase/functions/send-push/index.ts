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

type Alarm = { id: string; message: string; origin_endpoint: string | null; push_count: number };
type Sub = { id: string; endpoint: string; p256dh: string; auth: string };

async function pushAlarm(alarm: Alarm, subs: Sub[]) {
  const repeat = alarm.push_count > 1;
  const payload = JSON.stringify({
    title: repeat ? `🚨 NICU ALARM — not acknowledged (${alarm.push_count}/5)` : "🚨 NICU ALARM",
    body: alarm.message + "\nOpen the app and tap Acknowledge.",
    alarmId: alarm.id,
    tag: `nicu-${alarm.id}-${alarm.push_count}`,
  });
  let sent = 0, removed = 0, failed = 0;
  await Promise.all(subs.filter((s) => s.endpoint !== alarm.origin_endpoint).map(async (s) => {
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
  return { sent, removed, failed };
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

    const { data: subs, error } = await db.from("push_subscriptions").select("id, endpoint, p256dh, auth");
    if (error) throw error;

    const results = [];
    for (const a of alarms as Alarm[]) results.push({ id: a.id, n: a.push_count, ...(await pushAlarm(a, subs ?? [])) });
    return json({ ok: true, results });
  } catch (e) {
    console.error(e);
    return json({ error: (e as Error).message }, 500);
  }
});
