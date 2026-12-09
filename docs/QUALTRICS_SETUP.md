# Qualtrics setup for gated modules

Each module page runs: **Pre-test → Video → Post-test**. Each step unlocks only after the database confirms the step before it.

## What the dashboard adds to every survey link

| Field | Example | Meaning |
|---|---|---|
| `pid` | `CE-7K3Q9M` | Clinician's participant ID (never the email) |
| `mid` | `cme-3` | Module |
| `type` | `pre` or `post` | Which test |
| `aid` | a long random ID | This attempt (used to confirm completion) |
| `pre_aid` | a long random ID | Post-test only: the matching pre-test attempt |

Pre and post responses are linked through `pid` + `mid` (and `pre_aid`).

## In each Qualtrics survey (pre and post)

1. **Survey flow → Embedded Data** (first element): add `pid`, `mid`, `type`, `aid`, `pre_aid`. Leave the values blank ("Value will be set from panel or URL").
2. **Survey flow → Embedded Data** (last element, after all blocks): add `completed` = `1`. This marks a response that reached the end.
3. Survey options: allow one response per link session; keep "Prevent multiple submissions" off (the dashboard handles retakes).

## Workflow that confirms completion

In the survey: **Workflows → Create a workflow → Started when an event is received → Survey response** (Newly created responses).

Add a task: **Web Service**

- Method: `POST`
- URL: `https://<project>.supabase.co/functions/v1/qualtrics-hook`
  - Demo: `https://yjdcrwwhpxseyagpqalb.supabase.co/functions/v1/qualtrics-hook`
  - Production: `https://sqbwkbiskjgkmywuxewe.supabase.co/functions/v1/qualtrics-hook`
- Headers: `Content-Type: application/json` and `x-webhook-secret: <the secret you created>`
- Body (JSON):

```json
{
  "responseId": "${e://Field/ResponseID}",
  "surveyId": "${e://Field/SurveyID}",
  "recordedDate": "${e://Field/RecordedDate}",
  "pid": "${e://Field/pid}",
  "mid": "${e://Field/mid}",
  "type": "${e://Field/type}",
  "aid": "${e://Field/aid}",
  "finished": "${e://Field/completed}"
}
```

## The shared secret

Create a long random value yourself (for example from a password manager). Put it in two places only:

1. Supabase dashboard → **Edge Functions → Secrets** → `QUALTRICS_WEBHOOK_SECRET`
2. The Qualtrics Web Service header `x-webhook-secret`

Never put it in GitHub, an email, or a chat. Use a different secret for demo and production.

## In the dashboard

Admin page → **Modules** → open the module → paste the pre-test and post-test anonymous links, the video URL, and the video length in seconds → **Save**.

## Rules the system follows

- Opening a survey does not count. Only a Qualtrics response with `completed = 1` that matches the attempt counts.
- The video counts only after at least 90% of its length has passed, measured by both the page and the server.
- Each Qualtrics response is stored once (by ResponseID). Unmatched responses are stored and shown to admins, but unlock nothing.

## Follow-up survey (optional, e.g. 2 weeks after the post-test)

Set it up exactly like the post-test, in its own Qualtrics survey:

1. Survey flow, Embedded Data at the very top: `pid`, `mid`, `type`, `aid` (add `pre_aid` if you like). Set `completed` = `1` at the end of the flow.
2. Workflow: "Survey response" -> Web Service, the same cURL as the other surveys (it already sends `pid`, `mid`, `type`, `aid`).
3. Turn off any end-of-survey redirect.
4. In the admin panel open the module and fill in **Follow-up survey Qualtrics link**. **Follow-up opens this many days after the post-test** defaults to 14. Use 0 to test right after a post-test.

The site passes `type=followup`. The participant ID is the same one used for the pre- and post-test, so all three responses line up in the Progress table.
