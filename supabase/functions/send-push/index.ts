// send-push: delivers each new NICU alarm as a Web Push notification to every
// subscribed phone except the one that raised it. Called by the alarms_push DB trigger.
// The request body is not trusted: the function re-reads the alarm and sends it
// at most once, only if it is less than 2 minutes old.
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

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return json({ ok: true });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);

  let body: { alarm_id?: string; action?: string } = {};
  try { body = await req.json(); } catch { /* empty body */ }

  try {
    await ensureKeys();
    if (body.action === "init") return json({ ok: true });
    if (!body.alarm_id) return json({ error: "alarm_id required" }, 400);

    // Claim the alarm (only once, only if fresh)
    const since = new Date(Date.now() - 2 * 60 * 1000).toISOString();
    const { data: alarm } = await db.from("alarms")
      .update({ pushed_at: new Date().toISOString() })
      .eq("id", body.alarm_id).is("pushed_at", null).gte("created_at", since)
      .select("id, message, created_by, patient_id, origin_endpoint")
      .maybeSingle();
    if (!alarm) return json({ ok: true, skipped: true });

    let q = db.from("push_subscriptions").select("id, endpoint, p256dh, auth");
    if (alarm.origin_endpoint) q = q.neq("endpoint", alarm.origin_endpoint);
    const { data: subs, error } = await q;
    if (error) throw error;

    const payload = JSON.stringify({
      title: "🚨 NICU Team Alert",
      body: alarm.message,
      alarmId: alarm.id,
      tag: "nicu-" + alarm.id,
    });

    let sent = 0, removed = 0, failed = 0;
    await Promise.all((subs ?? []).map(async (s) => {
      try {
        await webpush.sendNotification(
          { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
          payload,
          { TTL: 3600, urgency: "high" },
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
    return json({ ok: true, sent, removed, failed });
  } catch (e) {
    console.error(e);
    return json({ error: (e as Error).message }, 500);
  }
});
