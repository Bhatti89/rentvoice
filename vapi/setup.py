"""Create or update the HarborKey leasing agent on Vapi (tools + assistant), pointing at our n8n webhooks.

  python3 setup.py https://<public host of the n8n webhooks>

Keys come from ~/.rentvoice/vapi.env (VAPI_PRIVATE_KEY) and ~/.rentvoice/n8n.env (VAPI_TOOL_SECRET).
Created IDs are kept in ~/.rentvoice/vapi_ids.json so re-running updates instead of duplicating.
"""
from __future__ import annotations

import json
import sys
import urllib.error
import urllib.request
from pathlib import Path

CFG = Path.home() / ".rentvoice"
API = "https://api.vapi.ai"


def read_env(name):
    out = {}
    for line in (CFG / name).read_text().splitlines():
        line = line.strip()
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


KEY = read_env("vapi.env")["VAPI_PRIVATE_KEY"]
SECRET = read_env("n8n.env")["VAPI_TOOL_SECRET"]
IDS_FILE = CFG / "vapi_ids.json"


def call(method, path, body=None):
    req = urllib.request.Request(API + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": f"Bearer {KEY}", "Content-Type": "application/json", "User-Agent": "rentvoice-setup/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        raise SystemExit(f"{method} {path}: {e.code} {e.read().decode()[:800]}")


TOOLS = {
    "search_listings": ("search-listings",
        "Search available HarborKey rentals. Call as soon as you know at least one of: bedrooms, budget, area, pets or move-in date.",
        {"bedrooms": {"type": "integer", "description": "Number of bedrooms wanted; 0 for a studio"},
         "max_rent": {"type": "integer", "description": "Maximum monthly rent in US dollars"},
         "neighborhood": {"type": "string", "description": "Area of Austin, e.g. Downtown, East Austin, Mueller, Hyde Park, Zilker, South Congress, North Loop, Riverside"},
         "pets": {"type": "string", "enum": ["none", "cat", "dog"], "description": "Pet the caller has"},
         "move_in_date": {"type": "string", "description": "Desired move-in date, YYYY-MM-DD"}}, []),
    "get_listing_details": ("listing-details",
        "Get full details of one listing (address, deposit, pet fee, parking, laundry, utilities, lease terms, requirements).",
        {"listing_id": {"type": "string", "description": "Listing ID such as HK-107"}}, ["listing_id"]),
    "check_viewing_slots": ("viewing-slots",
        "Get open in-person viewing times for a listing, starting from the caller's preferred date.",
        {"listing_id": {"type": "string", "description": "Listing ID such as HK-107"},
         "preferred_date": {"type": "string", "description": "Preferred viewing date, YYYY-MM-DD"}}, ["listing_id"]),
    "save_lead": ("save-lead",
        "Save or update the caller's details and qualification answers. Call whenever you learn new details; it is safe to call more than once.",
        {"name": {"type": "string"}, "phone": {"type": "string", "description": "Callback number"},
         "email": {"type": "string"}, "move_in_date": {"type": "string", "description": "YYYY-MM-DD"},
         "budget": {"type": "integer", "description": "Max monthly rent in USD"}, "bedrooms": {"type": "integer"},
         "occupants": {"type": "integer", "description": "How many people will live there"},
         "pets": {"type": "string", "description": "e.g. none, one cat, a small dog"},
         "monthly_income": {"type": "integer", "description": "Combined gross monthly household income in USD"},
         "listing_id": {"type": "string", "description": "Listing the caller is most interested in"},
         "notes": {"type": "string", "description": "Anything else useful for the leasing team"}}, []),
    "book_viewing": ("book-viewing",
        "Book a viewing: in person, or a live video tour for callers who can't come (out of town / abroad). Only use a slot value returned by check_viewing_slots, and only after the caller confirms the time and gives their name.",
        {"listing_id": {"type": "string"}, "slot": {"type": "string", "description": "Exact slot value from check_viewing_slots, e.g. 2026-10-08T15:00"},
         "viewing_type": {"type": "string", "enum": ["in-person", "video"], "description": "video = live video tour over a video call"},
         "name": {"type": "string", "description": "Caller's full name"}, "phone": {"type": "string"},
         "email": {"type": "string", "description": "For the confirmation email"}}, ["listing_id", "slot", "name"]),
}

# The prompt (persona, call flow, how to say prices and dates, when to hand over) is kept
# private. It sits next to this script and is not committed.
PROMPT = (Path(__file__).resolve().parent / "prompt.txt").read_text(encoding="utf-8")

STRUCTURED = {"type": "object", "properties": {
    "caller_name": {"type": "string"}, "email": {"type": "string"}, "phone": {"type": "string"},
    "occupants": {"type": "number"}, "monthly_income": {"type": "number"}, "bedrooms": {"type": "number"}, "budget": {"type": "number"},
    "move_in_date": {"type": "string"}, "pets": {"type": "string"}, "listing_ids_discussed": {"type": "array", "items": {"type": "string"}},
    "viewing_booked": {"type": "boolean"}, "wants_human_callback": {"type": "boolean"},
    "sentiment": {"type": "string", "enum": ["positive", "neutral", "negative"]}}}


def main():
    base = sys.argv[1].rstrip("/")
    ids = json.loads(IDS_FILE.read_text()) if IDS_FILE.exists() else {}
    headers = {"x-vapi-secret": SECRET}
    tool_ids = []
    for name, (path, desc, props, req) in TOOLS.items():
        body = {"type": "function", "async": False,
                "function": {"name": name, "description": desc, "parameters": {"type": "object", "properties": props, "required": req}},
                "server": {"url": f"{base}/webhook/vapi/{path}", "timeoutSeconds": 15, "headers": headers},
                "messages": [{"type": "request-response-delayed", "timingMilliseconds": 2500, "content": "One moment, I'm checking that for you."}]}
        if name in ids.get("tools", {}):
            tid = ids["tools"][name]
            body.pop("type")
            call("PATCH", f"/tool/{tid}", body)
        else:
            tid = call("POST", "/tool", body)["id"]
            ids.setdefault("tools", {})[name] = tid
        tool_ids.append(tid)
        IDS_FILE.write_text(json.dumps(ids, indent=1))
        print("tool", name, tid)

    assistant = {
        "name": "HarborKey Leasing Agent",
        "firstMessage": "Hi, thanks for calling HarborKey Rentals, this is Ava. Are you looking for a place to rent in Austin?",
        "model": {"provider": "openai", "model": "gpt-4.1-mini", "temperature": 0.3,
                  "messages": [{"role": "system", "content": PROMPT}], "toolIds": tool_ids},
        "voice": {"provider": "vapi", "voiceId": "Savannah"},
        "transcriber": {"provider": "deepgram", "model": "nova-2", "language": "en-US"},
        "endCallFunctionEnabled": True,
        "endCallMessage": "Thanks for calling HarborKey Rentals. Have a great day!",
        "maxDurationSeconds": 600,
        "silenceTimeoutSeconds": 30,
        "server": {"url": f"{base}/webhook/vapi/events", "timeoutSeconds": 20, "headers": headers},
        "serverMessages": ["end-of-call-report"],
        "artifactPlan": {"recordingEnabled": True},
        "analysisPlan": {"summaryPlan": {"enabled": True}, "structuredDataPlan": {"enabled": True, "schema": STRUCTURED},
                         "successEvaluationPlan": {"enabled": True, "rubric": "PassFail"}},
    }
    if "assistant" in ids:
        call("PATCH", f"/assistant/{ids['assistant']}", assistant)
    else:
        ids["assistant"] = call("POST", "/assistant", assistant)["id"]
    IDS_FILE.write_text(json.dumps(ids, indent=1))
    print("assistant", ids["assistant"])


if __name__ == "__main__":
    main()
