"""Build the RentVoice n8n workflows and push them to the local n8n (create or update by name, then activate).

  python3 build.py            # push + activate
  python3 build.py --export   # only write the JSON files next to this script (to share or review them)

Credentials and the API key come from ~/.rentvoice/n8n.env (never committed).
"""
from __future__ import annotations

import json
import urllib.error
import sys
import urllib.request
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
ENV = Path.home() / ".rentvoice" / "n8n.env"


def env():
    out = {}
    for line in ENV.read_text().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


E = env()
PG_CRED = {"postgres": {"id": "cIlmL1YPo7kMxOoa", "name": "RentVoice Postgres"}}
HDR_CRED = {"httpHeaderAuth": {"id": "6Osthe3TG8Q2uvtS", "name": "Vapi tool secret"}}


def nid():
    return str(uuid.uuid4())


def node(name, type_, version, pos, params, creds=None, **extra):
    n = {"id": nid(), "name": name, "type": type_, "typeVersion": version, "position": pos, "parameters": params}
    if creds:
        n["credentials"] = creds
    n.update(extra)
    return n


def webhook(name, path, pos, method="POST", auth=True):
    p = {"httpMethod": method, "path": path, "responseMode": "responseNode", "options": {}}
    if auth:
        p["authentication"] = "headerAuth"
    return node(name, "n8n-nodes-base.webhook", 2.1, pos, p, HDR_CRED if auth else None, webhookId=str(uuid.uuid5(uuid.NAMESPACE_URL, "rentvoice/" + path)))


def code(name, js, pos):
    return node(name, "n8n-nodes-base.code", 2, pos, {"jsCode": js})


def pg(name, query, pos, replacement="={{ [JSON.stringify($json)] }}"):
    return node(name, "n8n-nodes-base.postgres", 2.6, pos,
                {"operation": "executeQuery", "query": query, "options": {"queryReplacement": replacement}}, PG_CRED)


def respond(name, body_expr, pos, code_=200):
    return node(name, "n8n-nodes-base.respondToWebhook", 1.5, pos,
                {"respondWith": "json", "responseBody": body_expr, "options": {"responseCode": code_}})


def sticky(text, pos, w=420, h=220, color=5):
    return node(nid()[:8], "n8n-nodes-base.stickyNote", 1, pos, {"content": text, "width": w, "height": h, "color": color})


def chain(*names):
    c = {}
    for a, b in zip(names, names[1:]):
        c.setdefault(a, {"main": [[]]})["main"][0].append({"node": b, "type": "main", "index": 0})
    return c


PARSE_JS = r"""// Vapi sends tool calls as {message: {type: "tool-calls", toolCallList: [...], call: {...}}}
const body = $input.first().json.body || {};
const msg = body.message || body;
const tc = (msg.toolCallList || msg.toolCalls || (msg.toolWithToolCallList || []).map(t => t.toolCall) || [])[0] || {};
const fn = tc.function || {};
let args = fn.arguments ?? tc.arguments ?? body.args ?? {};
if (typeof args === 'string') { try { args = JSON.parse(args); } catch (e) { args = {}; } }
const call = msg.call || {};
return [{ json: {
  toolCallId: tc.id || 'manual-test',
  tool: fn.name || tc.name || null,
  args,
  callId: call.id || body.callId || null,
  caller: (call.customer || {}).number || null,
} }];"""

RESULT_JS = r"""// Vapi expects {results: [{toolCallId, result}]}; the agent reads `result` out loud (in its own words)
const req = $('Parse Vapi request').first().json;
const r = $input.first().json.r || {};
return [{ json: { results: [{ toolCallId: req.toolCallId, result: r.say || 'Sorry, something went wrong.' }], data: r } }];"""

RESPOND_BODY = "={{ JSON.stringify({ results: $json.results }) }}"


def tool_workflow(title, path, sql, note, extra_nodes=None, extra_conn=None):
    nodes = [
        sticky(note, [-40, -260], 760, 200),
        webhook("Vapi tool call", path, [0, 0]),
        code("Parse Vapi request", PARSE_JS, [240, 0]),
        pg("Run tool in Postgres", sql, [480, 0]),
        code("Format for Vapi", RESULT_JS, [720, 0]),
        respond("Reply to agent", RESPOND_BODY, [960, 0]),
    ]
    conns = chain("Vapi tool call", "Parse Vapi request", "Run tool in Postgres", "Format for Vapi", "Reply to agent")
    if extra_nodes:
        nodes += extra_nodes
        for k, v in (extra_conn or {}).items():
            conns.setdefault(k, {"main": [[]]})["main"][0] += v["main"][0]
    return {"name": title, "nodes": nodes, "connections": conns,
            "settings": {"executionOrder": "v1", "saveDataSuccessExecution": "all", "saveManualExecutions": True, "timezone": "America/Chicago"}}


ARGS = "($1::jsonb)->'args'"
CALL = "($1::jsonb)->>'callId', ($1::jsonb)->>'caller'"

BOOK_NOTIFY_JS = r"""// Build the confirmation + owner alert. Connect Gmail / Twilio / Slack credentials to the disabled nodes to send them.
const d = $input.first().json.data || {};
if (!d.booked) return [];
const b = d.booking, l = d.listing, lead = d.lead || {};
const when = new Date(b.starts_at).toLocaleString('en-US', { timeZone: 'America/Chicago', weekday: 'long', month: 'long', day: 'numeric', hour: 'numeric', minute: '2-digit' });
return [{ json: {
  to_email: b.email, to_phone: b.phone,
  subject: `Viewing confirmed: ${l.title} — ${when}`,
  text: `Hi ${b.name},\n\nYour viewing of ${l.title} is booked for ${when} (Austin time).\nAddress: ${l.address}\nBooking number: HK${String(b.id).padStart(4, '0')}\n\nNeed to reschedule? Just call us back.\n\nHarborKey Rentals`,
  owner_alert: `New viewing booked by the AI agent: ${b.name} (${b.phone || 'no phone'}) for ${l.id} ${l.title} on ${when}. Lead score ${lead.score ?? '-'} (${lead.tier ?? '-'}).`,
} }];"""

EOC_JS = r"""// Only the end-of-call report is stored; other server messages are acknowledged and ignored.
const body = $input.first().json.body || {};
const m = body.message || {};
if (m.type !== 'end-of-call-report') return [{ json: { skip: true, type: m.type || null } }];
const call = m.call || {};
const art = m.artifact || {};
const an = m.analysis || {};
return [{ json: { skip: false, report: {
  id: call.id,
  started_at: m.startedAt || call.startedAt || null,
  ended_at: m.endedAt || call.endedAt || null,
  duration_s: m.durationSeconds ?? null,
  caller: (call.customer || {}).number || null,
  channel: call.type === 'webCall' ? 'web' : 'phone',
  ended_reason: m.endedReason || null,
  summary: an.summary || m.summary || null,
  transcript: art.transcript || m.transcript || null,
  recording_url: (art.recording && (art.recording.mono?.combinedUrl || art.recording.stereoUrl)) || art.recordingUrl || m.recordingUrl || null,
  cost_usd: m.cost ?? null,
  analysis: { structuredData: an.structuredData || null, successEvaluation: an.successEvaluation ?? null },
} } }];"""

DASH_SQL = "SELECT rentvoice.web_dashboard() AS d"


def workflows():
    wf = []
    wf.append(tool_workflow("RentVoice · Tool · search_listings", "vapi/search-listings",
        f"SELECT rentvoice.tool_search({ARGS}) AS r",
        "## search_listings\nVapi calls this when the caller describes what they want (bedrooms, budget, area, pets, move-in).\nReturns up to 3 matching listings; relaxes area/budget if nothing matches."))
    wf.append(tool_workflow("RentVoice · Tool · get_listing_details", "vapi/listing-details",
        f"SELECT rentvoice.tool_details({ARGS}) AS r",
        "## get_listing_details\nFull facts for one listing: address, deposit, pet fee, parking, laundry, utilities, lease terms."))
    wf.append(tool_workflow("RentVoice · Tool · check_viewing_slots", "vapi/viewing-slots",
        f"SELECT rentvoice.tool_slots({ARGS}) AS r",
        "## check_viewing_slots\nOpen viewing times for a listing from the preferred date (Mon–Fri 10–6, Sat 11–3, Austin time),\nminus slots already booked."))
    wf.append(tool_workflow("RentVoice · Tool · save_lead", "vapi/save-lead",
        f"SELECT rentvoice.tool_save_lead({ARGS}, {CALL}) AS r",
        "## save_lead\nCreates/updates the lead for this call (one lead per call) and scores it 0–100:\nincome vs rent (3x rule), move-in timing, contact details → hot / warm / cold."))
    notify = [
        code("Build confirmation", BOOK_NOTIFY_JS, [1200, 0]),
        node("Email confirmation (connect Gmail)", "n8n-nodes-base.gmail", 2.1, [1440, -100],
             {"sendTo": "={{ $json.to_email }}", "subject": "={{ $json.subject }}", "emailType": "text", "message": "={{ $json.text }}", "options": {}},
             disabled=True),
        node("SMS confirmation (connect Twilio)", "n8n-nodes-base.twilio", 1, [1440, 100],
             {"to": "={{ $json.to_phone }}", "from": "+10000000000", "message": "={{ $json.text }}"}, disabled=True),
        node("Alert leasing team (connect Slack)", "n8n-nodes-base.slack", 2.3, [1440, 300],
             {"select": "channel", "channelId": {"__rl": True, "mode": "name", "value": "#leasing"}, "text": "={{ $json.owner_alert }}", "otherOptions": {}},
             disabled=True),
    ]
    conn = chain("Reply to agent", "Build confirmation")
    conn["Build confirmation"] = {"main": [[{"node": n, "type": "main", "index": 0} for n in
                                            ("Email confirmation (connect Gmail)", "SMS confirmation (connect Twilio)", "Alert leasing team (connect Slack)")]]}
    wf.append(tool_workflow("RentVoice · Tool · book_viewing", "vapi/book-viewing",
        f"SELECT rentvoice.tool_book({ARGS}, {CALL}) AS r",
        "## book_viewing\nBooks the viewing (a slot can never be double-booked), links it to the lead, replies to the agent,\nTHEN sends the confirmation and alerts the team — so the caller never waits for email/SMS.",
        notify, conn))

    eoc = [
        sticky("## Vapi call events\nVapi posts server messages here. The end-of-call report (summary, transcript, recording, cost,\nstructured data) is stored in `rentvoice.calls`; the summary becomes the lead's note.", [-40, -260], 760, 200),
        webhook("Vapi server message", "vapi/events", [0, 0]),
        code("Read end-of-call report", EOC_JS, [240, 0]),
        node("Is it a report?", "n8n-nodes-base.if", 2.2, [480, 0], {
            "conditions": {"options": {"caseSensitive": True, "leftValue": "", "typeValidation": "loose", "version": 2},
                           "conditions": [{"id": nid(), "leftValue": "={{ $json.skip }}", "rightValue": False,
                                           "operator": {"type": "boolean", "operation": "false", "singleValue": True}}],
                           "combinator": "and"}, "options": {}}),
        pg("Save call", "SELECT rentvoice.save_call($1::jsonb) AS r", [720, -100], "={{ [JSON.stringify($json.report)] }}"),
        respond("OK", '={{ JSON.stringify({ ok: true }) }}', [960, 0]),
    ]
    c = chain("Vapi server message", "Read end-of-call report", "Is it a report?")
    c["Is it a report?"] = {"main": [[{"node": "Save call", "type": "main", "index": 0}], [{"node": "OK", "type": "main", "index": 0}]]}
    c["Save call"] = {"main": [[{"node": "OK", "type": "main", "index": 0}]]}
    wf.append({"name": "RentVoice · Call events (end-of-call report)", "nodes": eoc, "connections": c,
               "settings": {"executionOrder": "v1", "timezone": "America/Chicago"}})

    dash = [
        sticky("## Dashboard API\nRead-only JSON for the RentVoice dashboard: stats, calls, leads, bookings, listings.\nPhone numbers and emails are masked.", [-40, -260], 640, 180),
        webhook("Dashboard request", "rv/dashboard", [0, 0], method="GET", auth=False),
        pg("Dashboard data", DASH_SQL, [240, 0], replacement=""),
        node("Send JSON", "n8n-nodes-base.respondToWebhook", 1.5, [480, 0],
             {"respondWith": "json", "responseBody": "={{ JSON.stringify($json.d) }}",
              "options": {"responseHeaders": {"entries": [{"name": "Cache-Control", "value": "no-store"}]}}}),
    ]
    wf.append({"name": "RentVoice · Dashboard API", "nodes": dash, "connections": chain("Dashboard request", "Dashboard data", "Send JSON"),
               "settings": {"executionOrder": "v1", "saveDataSuccessExecution": "none", "timezone": "America/Chicago"}})
    # ---- website endpoints (public site + leasing console) ----
    def web(title, path, method, sql, note, replacement="", body="={{ JSON.stringify($json.d) }}"):
        nodes = [
            sticky(note, [-40, -220], 620, 160),
            webhook("Website request", path, [0, 0], method=method, auth=False),
            pg("Query", sql, [240, 0], replacement=replacement),
            node("Send JSON", "n8n-nodes-base.respondToWebhook", 1.5, [480, 0],
                 {"respondWith": "json", "responseBody": body,
                  "options": {"responseHeaders": {"entries": [{"name": "Cache-Control", "value": "no-store"}]}}}),
        ]
        return {"name": title, "nodes": nodes, "connections": chain("Website request", "Query", "Send JSON"),
                "settings": {"executionOrder": "v1", "saveDataSuccessExecution": "none", "timezone": "America/Chicago"}}

    wf.append(web("RentVoice · Web · listings", "rv/listings", "GET", "SELECT rentvoice.web_listings() AS d",
                  "## Listings for the website\nEvery listing plus its next free viewing slot and live interest counts."))
    wf.append(web("RentVoice · Web · viewing slots", "rv/slots", "GET", "SELECT rentvoice.web_slots($1, $2) AS d",
                  "## Viewing slots\n`?listing=HK-107&date=2026-10-09` → open slots for the booking widget.",
                  replacement="={{ [ $json.query.listing || '', $json.query.date || '' ] }}"))
    wf.append(web("RentVoice · Web · book viewing", "rv/book", "POST", "SELECT rentvoice.web_book($1::jsonb) AS d",
                  "## Book from the website\nSame booking rules as the voice agent (no double booking), honeypot + rate limit.\nLead source = web.",
                  replacement="={{ [ JSON.stringify($json.body || {}) ] }}"))
    wf.append(web("RentVoice · Web · lead status", "rv/lead-status", "POST", "SELECT rentvoice.set_lead_status(($1::jsonb->>'id')::int, $1::jsonb->>'status') AS d",
                  "## Move a lead through the pipeline\nnew → contacted → viewing → applied → leased / lost",
                  replacement="={{ [ JSON.stringify($json.body || {}) ] }}"))
    wf.append(web("RentVoice · Web · call detail", "rv/call", "GET", "SELECT rentvoice.web_call($1) AS d",
                  "## One call\nSummary, transcript, analysis, the lead and bookings it produced. Phone/email masked.",
                  replacement="={{ [ $json.query.id || '' ] }}", body="={{ JSON.stringify($json.d || {error: 'not found'}) }}"))
    return wf


def api(method, path, body=None):
    req = urllib.request.Request(E["N8N_URL"] + "/api/v1" + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"X-N8N-API-KEY": E["N8N_API_KEY"], "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            return json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        raise SystemExit(f"{method} {path}: {e.code} {e.read().decode()[:500]}")


def main():
    wfs = workflows()
    out = HERE / "export"
    out.mkdir(exist_ok=True)
    for w in wfs:
        slug = w["name"].split("·")[-1].strip().lower().replace(" ", "-").replace("(", "").replace(")", "")
        (out / f"{slug}.json").write_text(json.dumps(w, indent=1))
    if "--export" in sys.argv:
        print("exported", len(wfs))
        return
    existing = {w["name"]: w for w in api("GET", "/workflows?limit=100")["data"]}
    for w in wfs:
        if w["name"] in existing:
            wid = existing[w["name"]]["id"]
            api("PUT", f"/workflows/{wid}", w)
        else:
            wid = api("POST", "/workflows", w)["id"]
        api("POST", f"/workflows/{wid}/activate")
        print("ok", wid, w["name"])


if __name__ == "__main__":
    main()
