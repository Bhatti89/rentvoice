# RentVoice

**AI voice agent for a rental company**

Ava answers renter calls by phone or from a button on the website. She searches the listings, checks whether the caller fits, books a viewing and saves the lead. Every call lands in a dashboard with its recording, transcript and summary.

**Live:** https://rentvoice.twinstackstudio.com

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

## Source code

The source code and workflows are private. This repository shows what the system does and how it is built. I'm happy to walk through the design in an interview.

© 2026 Wasil Nadeem. All rights reserved.
