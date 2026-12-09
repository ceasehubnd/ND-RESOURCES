// Saves a "Suggest a Topic" entry for the signed-in user and emails it to the CEASE team.
// Secrets (Supabase dashboard → Edge Functions → Secrets, never in code):
//   SMTP_PASS  – Gmail app password for the sending account (required for email)
//   SMTP_USER  – sending account (default ceasehub@gmail.com)
//   NOTIFY_TO  – comma-separated recipients (default ndsu.cease@ndsu.edu,ceasehub@gmail.com)
import { createClient } from "npm:@supabase/supabase-js@2";
import nodemailer from "npm:nodemailer@6";

const CORS = {
  "Access-Control-Allow-Origin": "https://ceasehubnd.github.io",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...CORS, "content-type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  let text = "";
  try { text = String((await req.json()).text ?? "").trim(); } catch { return json({ error: "Bad request" }, 400); }

  const url = Deno.env.get("SUPABASE_URL")!;
  const asUser = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
    auth: { persistSession: false },
  });
  const { data, error } = await asUser.rpc("add_topic_suggestion", { p_text: text });
  if (error) return json({ error: error.message }, 400);

  let emailed = false;
  const pass = Deno.env.get("SMTP_PASS");
  if (pass) {
    try {
      const user = Deno.env.get("SMTP_USER") ?? "ceasehub@gmail.com";
      const to = Deno.env.get("NOTIFY_TO") ?? "ndsu.cease@ndsu.edu,ceasehub@gmail.com";
      const site = url.includes("yjdcrwwhpxseyagpqalb") ? "DEMO site" : "Clinician Hub";
      const t = nodemailer.createTransport({ host: "smtp.gmail.com", port: 465, secure: true, auth: { user, pass } });
      await t.sendMail({
        from: `"ND Clinician Hub" <${user}>`, to,
        subject: `[${site}] New CME topic suggestion`,
        text: `A clinician suggested a new CME topic on the ${site}:\n\n"${data.text}"\n\n` +
              `Participant ID: ${data.participant_id}\nSubmitted: ${new Date().toISOString()}\n\n` +
              `All suggestions and votes are on the dashboard's CME Module tab.`,
      });
      emailed = true;
      const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
      await admin.from("topic_suggestions").update({ emailed_at: new Date().toISOString() }).eq("id", data.id);
    } catch (_e) { emailed = false; }
  }
  return json({ ok: true, id: data.id, emailed });
});
