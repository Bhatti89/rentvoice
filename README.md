# RentVoice

**AI voice agent for a rental company**

Ava answers renter calls by phone or from a button on the website. She searches the listings, checks whether the caller fits, books a viewing and saves the lead. Every call lands in a dashboard with its recording, transcript and summary.

![How RentVoice works: caller → Vapi → n8n workflows → PostgreSQL and follow-ups](./assets/rentvoice-howitworks.png)

## What it does

- **Voice conversation:** speech-to-text, an LLM and a natural voice, with tool calls during the call.
- **Every action is an automation workflow:** search homes, answer questions about a property, check open viewing slots, book a viewing, qualify the caller, save the lead.
- **Call records:** each call is stored with its recording, transcript, AI summary, extracted details and cost.
- **Follow-ups:** email, SMS and Slack alerts after the call.
- **Talk from the browser:** no phone needed.

| Homes | Leasing console |
| --- | --- |
| ![Homes](./assets/rentvoice-1.png) | ![Leasing console](./assets/rentvoice-2.png) |

![Listing page with viewing booking](./assets/rentvoice-4.png)

## Architecture

```mermaid
flowchart LR
  CALL[Caller] -->|phone / web call| VAPI[Voice agent<br/>STT · LLM · TTS]
  VAPI -->|tool calls| WH[Webhook proxy]
  WH --> N8N[n8n workflows<br/>search homes · book viewings · follow-up]
  N8N --> PG[(PostgreSQL<br/>listings · leads · viewings · calls)]
  PG --> UI[React site + leasing console<br/>recordings · transcripts]
```

## Tech stack

Vapi · Deepgram · GPT-4.1 mini · n8n · Webhooks · PostgreSQL · Python · React · Tailwind CSS

HarborKey Rentals and its listings are fictional.

## What's in this repository

The backend logic: the database and the SQL functions behind the agent's tools, the code that builds the n8n workflows, and the Vapi setup.

| File | What it does |
| --- | --- |
| `db/schema.sql` | Listings, viewing slots, leads, calls and bookings, plus slot search and lead scoring |
| `db/tools.sql` | The SQL functions behind each tool the agent calls: search, details, free slots, save lead, book, save call |
| `db/v2.sql` | Video tours, lead source, safe casts, and a lead fallback from the call analysis |
| `workflows/build.py` | Builds the n8n workflows in code and pushes them to n8n: create or update by name, then activate |
| `vapi/setup.py` | Creates the Vapi tools and the assistant (model, voice, transcriber, call analysis) pointed at the n8n webhooks |

Not in this repo: the agent's prompt, the exported workflow files, the dashboard and the demo data. If you're hiring and want to see the rest, email me (the address is on my profile) and I'll walk you through the whole system on a call.

The code is here to read and review, not to reuse. See [LICENSE](LICENSE).

© 2026 Wasil Nadeem. All rights reserved.
