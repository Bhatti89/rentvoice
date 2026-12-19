-- Tool functions the n8n workflows call for the Vapi agent.
-- Each takes the tool arguments (+ call info) as jsonb and returns jsonb:
--   {"say": "<short text the voice agent reads>", ...extra data for the dashboard/notifications}
SET search_path TO rentvoice;

CREATE OR REPLACE FUNCTION fmt_listing_short(l listings) RETURNS text LANGUAGE sql IMMUTABLE SET search_path = rentvoice, public AS $$
  SELECT format('%s: %s (%s), %s, $%s a month, available %s, pets: %s.',
    l.id, l.title, l.neighborhood,
    CASE WHEN l.beds = 0 THEN 'studio' ELSE l.beds || ' bed ' || (l.baths::float8)::text || ' bath' END,
    to_char(l.rent, 'FM9,999'),
    CASE WHEN l.available_from <= current_date THEN 'now' ELSE to_char(l.available_from, 'FMMonth FMDD') END,
    l.pets)
$$;

CREATE OR REPLACE FUNCTION nullif_blank(t text) RETURNS text LANGUAGE sql IMMUTABLE SET search_path = rentvoice, public AS $$
  SELECT nullif(btrim(coalesce(t, '')), '')
$$;

-- 1. search_listings {bedrooms, max_rent, neighborhood, pets, move_in_date}
CREATE OR REPLACE FUNCTION tool_search(a jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = rentvoice, public AS $$
DECLARE
  rows listings[];
  r listings;
  txt text := '';
  beds int := (a->>'bedrooms')::int;
  max_rent int := (a->>'max_rent')::int;
  hood text := nullif_blank(a->>'neighborhood');
  pets text := lower(nullif_blank(a->>'pets'));
  move_in date := (nullif_blank(a->>'move_in_date'))::date;
BEGIN
  SELECT array_agg(s) INTO rows FROM search_listings(beds, max_rent, hood, pets, move_in) s;
  IF rows IS NULL THEN
    -- relax: drop the neighborhood, then allow 10% more rent
    SELECT array_agg(s) INTO rows FROM search_listings(beds, (max_rent * 1.10)::int, NULL, pets, move_in) s;
    IF rows IS NULL THEN
      RETURN jsonb_build_object('say', 'No exact match. Nothing available with those requirements right now. Offer to take their details so a leasing agent can call back when something opens up, or suggest changing the budget, bedrooms or area.', 'count', 0);
    END IF;
    txt := 'No exact match; closest options: ';
  END IF;
  FOREACH r IN ARRAY rows LOOP
    txt := txt || fmt_listing_short(r) || ' ';
  END LOOP;
  RETURN jsonb_build_object('say', btrim(txt), 'count', cardinality(rows), 'ids', (SELECT jsonb_agg(x.id) FROM unnest(rows) x));
END $$;

-- 2. get_listing_details {listing_id}
CREATE OR REPLACE FUNCTION tool_details(a jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = rentvoice, public AS $$
DECLARE l listings;
BEGIN
  SELECT * INTO l FROM listings WHERE id = upper(btrim(a->>'listing_id'));
  IF NOT FOUND THEN
    RETURN jsonb_build_object('say', 'That listing ID was not found. Use search_listings first.');
  END IF;
  RETURN jsonb_build_object('say', format(
    '%s Address: %s. %s sq ft. Deposit $%s. Pet fee $%s a month. Parking: %s. Laundry: %s. Utilities: %s.%s Amenities: %s. %s Lease: 12 months standard; 6 months for $150 more a month. Application fee $50 per adult, income should be about 3 times the rent. Status: %s.',
    fmt_listing_short(l), l.address, l.sqft, to_char(l.deposit, 'FM9,999'), l.pet_fee, l.parking, l.laundry, l.utilities,
    CASE WHEN l.furnished THEN ' Furnished.' ELSE '' END, array_to_string(l.amenities, ', '), l.description, l.status),
    'listing', to_jsonb(l));
END $$;

-- 3. check_viewing_slots {listing_id, preferred_date}
CREATE OR REPLACE FUNCTION tool_slots(a jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = rentvoice, public AS $$
DECLARE
  lid text := upper(btrim(a->>'listing_id'));
  d date := coalesce((nullif_blank(a->>'preferred_date'))::date, (now() AT TIME ZONE 'America/Chicago')::date);
  txt text;
  js jsonb;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM listings WHERE id = lid) THEN
    RETURN jsonb_build_object('say', 'That listing ID was not found.');
  END IF;
  IF d < (now() AT TIME ZONE 'America/Chicago')::date THEN d := (now() AT TIME ZONE 'America/Chicago')::date; END IF;
  SELECT string_agg(label || ' [slot ' || to_char(starts_at AT TIME ZONE 'America/Chicago', 'YYYY-MM-DD"T"HH24:MI') || ']', '; '),
         jsonb_agg(to_char(starts_at AT TIME ZONE 'America/Chicago', 'YYYY-MM-DD"T"HH24:MI'))
    INTO txt, js
    -- spread the offer over days and times of day instead of eight back-to-back morning slots
    FROM (SELECT * FROM free_slots(lid, d, 4) f
          WHERE extract(minute FROM f.starts_at AT TIME ZONE 'America/Chicago') = 0
            AND extract(hour FROM f.starts_at AT TIME ZONE 'America/Chicago') IN (10, 11, 13, 15, 17)
          LIMIT 6) s;
  IF txt IS NULL THEN
    RETURN jsonb_build_object('say', 'No viewing slots in the next few days for that date. Try a later date.', 'slots', '[]'::jsonb);
  END IF;
  RETURN jsonb_build_object('say', 'Open viewing times (Austin time): ' || txt || '. Offer two or three of these; when booking pass the slot value exactly.', 'slots', js);
END $$;

-- shared: create or update the lead for this call
CREATE OR REPLACE FUNCTION upsert_lead(a jsonb, call_id text, caller text) RETURNS leads LANGUAGE plpgsql SET search_path = rentvoice, public AS $$
DECLARE
  l leads;
  rent int;
BEGIN
  SELECT * INTO l FROM leads WHERE leads.call_id = upsert_lead.call_id AND upsert_lead.call_id IS NOT NULL ORDER BY id DESC LIMIT 1;
  IF NOT FOUND THEN
    INSERT INTO leads (call_id) VALUES (upsert_lead.call_id) RETURNING * INTO l;
  END IF;
  UPDATE leads SET
    name = coalesce(nullif_blank(a->>'name'), name),
    phone = coalesce(nullif_blank(a->>'phone'), phone, nullif_blank(caller)),
    email = coalesce(lower(nullif_blank(a->>'email')), email),
    move_in = coalesce((nullif_blank(a->>'move_in_date'))::date, move_in),
    budget = coalesce((a->>'budget')::int, (a->>'max_rent')::int, budget),
    beds = coalesce((a->>'bedrooms')::int, beds),
    occupants = coalesce((a->>'occupants')::int, occupants),
    pets = coalesce(nullif_blank(a->>'pets'), pets),
    monthly_income = coalesce((a->>'monthly_income')::int, monthly_income),
    listing_id = coalesce((SELECT id FROM listings WHERE id = upper(btrim(a->>'listing_id'))), listing_id),
    notes = coalesce(nullif_blank(a->>'notes'), notes)
  WHERE id = l.id RETURNING * INTO l;
  SELECT listings.rent INTO rent FROM listings WHERE id = l.listing_id;
  UPDATE leads SET
    score = score_lead(l.monthly_income, coalesce(rent, l.budget), l.move_in, l.phone IS NOT NULL, l.email IS NOT NULL),
    tier = CASE WHEN score_lead(l.monthly_income, coalesce(rent, l.budget), l.move_in, l.phone IS NOT NULL, l.email IS NOT NULL) >= 75 THEN 'hot'
                WHEN score_lead(l.monthly_income, coalesce(rent, l.budget), l.move_in, l.phone IS NOT NULL, l.email IS NOT NULL) >= 50 THEN 'warm'
                ELSE 'cold' END
  WHERE id = l.id RETURNING * INTO l;
  RETURN l;
END $$;

-- 4. save_lead {name, phone, email, move_in_date, budget, bedrooms, occupants, pets, monthly_income, listing_id, notes}
CREATE OR REPLACE FUNCTION tool_save_lead(a jsonb, call_id text, caller text) RETURNS jsonb LANGUAGE plpgsql SET search_path = rentvoice, public AS $$
DECLARE l leads;
BEGIN
  l := upsert_lead(a, call_id, caller);
  RETURN jsonb_build_object('say', 'Saved the caller''s details.' ||
      CASE WHEN l.monthly_income IS NOT NULL AND l.listing_id IS NOT NULL
             AND l.monthly_income < 3 * (SELECT rent FROM listings WHERE id = l.listing_id)
           THEN ' Note: their income is under 3x the rent; mention that a guarantor or co-signer is accepted.' ELSE '' END,
    'lead', to_jsonb(l));
END $$;

-- 5. book_viewing {listing_id, slot, name, phone, email}
CREATE OR REPLACE FUNCTION tool_book(a jsonb, call_id text, caller text) RETURNS jsonb LANGUAGE plpgsql SET search_path = rentvoice, public AS $$
DECLARE
  lid text := upper(btrim(a->>'listing_id'));
  ts timestamptz;
  l leads;
  b bookings;
  li listings;
  alts text;
BEGIN
  SELECT * INTO li FROM listings WHERE id = lid;
  IF NOT FOUND THEN RETURN jsonb_build_object('say', 'That listing ID was not found.', 'booked', false); END IF;
  IF nullif_blank(a->>'name') IS NULL THEN
    RETURN jsonb_build_object('say', 'Ask for the caller''s full name before booking.', 'booked', false);
  END IF;
  BEGIN
    ts := (replace(nullif_blank(a->>'slot'), 'T', ' ')::timestamp) AT TIME ZONE 'America/Chicago';
  EXCEPTION WHEN others THEN
    RETURN jsonb_build_object('say', 'The slot format was not understood. Call check_viewing_slots and pass a slot value exactly.', 'booked', false);
  END;
  IF NOT EXISTS (SELECT 1 FROM free_slots(lid, (ts AT TIME ZONE 'America/Chicago')::date, 1) f WHERE f.starts_at = ts) THEN
    SELECT string_agg(label || ' [slot ' || to_char(starts_at AT TIME ZONE 'America/Chicago', 'YYYY-MM-DD"T"HH24:MI') || ']', '; ')
      INTO alts FROM (SELECT * FROM free_slots(lid, (ts AT TIME ZONE 'America/Chicago')::date, 3) LIMIT 4) s;
    RETURN jsonb_build_object('say', 'That time is not available. Nearby open times: ' || coalesce(alts, 'none in the next days') || '.', 'booked', false);
  END IF;
  l := upsert_lead(a, call_id, caller);
  INSERT INTO bookings (listing_id, lead_id, call_id, name, phone, email, starts_at)
    VALUES (lid, l.id, call_id, a->>'name', coalesce(nullif_blank(a->>'phone'), l.phone), coalesce(lower(nullif_blank(a->>'email')), l.email), ts)
    RETURNING * INTO b;
  UPDATE leads SET status = 'viewing' WHERE id = l.id;
  RETURN jsonb_build_object('say', format('Booked: viewing of %s at %s on %s (Austin time). Booking number %s. The agent will meet them at %s. A confirmation will be sent.',
      li.title, to_char(ts AT TIME ZONE 'America/Chicago', 'HH12:MI AM'), to_char(ts AT TIME ZONE 'America/Chicago', 'FMDay, FMMonth FMDD'), 'HK' || lpad(b.id::text, 4, '0'), li.address),
    'booked', true, 'booking', to_jsonb(b), 'listing', jsonb_build_object('id', li.id, 'title', li.title, 'address', li.address), 'lead', to_jsonb(l));
EXCEPTION WHEN unique_violation THEN
  RETURN jsonb_build_object('say', 'Someone just took that time. Call check_viewing_slots again and offer another time.', 'booked', false);
END $$;

-- 6. end-of-call report from Vapi
CREATE OR REPLACE FUNCTION save_call(c jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path = rentvoice, public AS $$
BEGIN
  INSERT INTO calls (id, started_at, ended_at, duration_s, caller, channel, ended_reason, summary, transcript, recording_url, cost_usd, analysis)
  VALUES (c->>'id', (c->>'started_at')::timestamptz, (c->>'ended_at')::timestamptz, round((c->>'duration_s')::numeric)::int,
          nullif_blank(c->>'caller'), c->>'channel', c->>'ended_reason', c->>'summary', c->>'transcript', nullif_blank(c->>'recording_url'),
          (c->>'cost_usd')::numeric, c->'analysis')
  ON CONFLICT (id) DO UPDATE SET ended_at = excluded.ended_at, duration_s = excluded.duration_s, ended_reason = excluded.ended_reason,
    summary = excluded.summary, transcript = excluded.transcript, recording_url = excluded.recording_url, cost_usd = excluded.cost_usd,
    analysis = excluded.analysis;
  -- the call summary becomes the lead's note when the agent didn't write one
  UPDATE leads SET notes = coalesce(notes, c->>'summary') WHERE call_id = c->>'id';
  RETURN jsonb_build_object('saved', true, 'lead_id', (SELECT id FROM leads WHERE call_id = c->>'id' ORDER BY id DESC LIMIT 1));
END $$;
