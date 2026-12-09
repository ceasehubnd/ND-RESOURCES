// Receives "survey response recorded" calls from a Qualtrics Workflow (Web Service task).
// Deploy with JWT verification OFF; access is checked with the shared secret header instead.
// Secrets (set in the Supabase dashboard, never in code): QUALTRICS_WEBHOOK_SECRET.
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase automatically.
import { createClient } from "npm:@supabase/supabase-js@2";

function same(a: string, b: string) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });
  const secret = Deno.env.get("QUALTRICS_WEBHOOK_SECRET") ?? "";
  const given = req.headers.get("x-webhook-secret") ?? "";
  if (!secret || !same(given, secret)) return new Response("Unauthorized", { status: 401 });

  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return new Response("Bad JSON", { status: 400 }); }

  const pick = (k: string) => (typeof body[k] === "string" || typeof body[k] === "number") ? String(body[k]) : null;
  const payload = {
    responseId: pick("responseId"), surveyId: pick("surveyId"), recordedDate: pick("recordedDate"),
    pid: pick("pid"), mid: pick("mid"), type: pick("type"), aid: pick("aid"), finished: pick("finished"),
  };
  if (!payload.responseId) return new Response("responseId required", { status: 400 });

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    { auth: { persistSession: false } });
  const { data, error } = await admin.rpc("record_qualtrics_response", { p: payload });
  if (error) return new Response(JSON.stringify({ error: "could not record" }), { status: 500 });
  return new Response(JSON.stringify({ result: data }), { headers: { "content-type": "application/json" } });
});
