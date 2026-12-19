-- RentVoice v2: video tours, lead source, safe casts, lead fallback from the call analysis,
-- and the read/write functions behind the multi-page site.
SET search_path TO rentvoice;

ALTER TABLE bookings ADD COLUMN IF NOT EXISTS viewing_type text NOT NULL DEFAULT 'in-person';  -- in-person | video
ALTER TABLE leads ADD COLUMN IF NOT EXISTS source text NOT NULL DEFAULT 'voice';                -- voice | web
ALTER TABLE leads ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
ALTER TABLE bookings DROP CONSTRAINT IF EXISTS bookings_listing_id_starts_at_key;
DROP INDEX IF EXISTS bookings_one_per_slot;
CREATE UNIQUE INDEX bookings_one_per_slot ON bookings (listing_id, starts_at) WHERE status = 'confirmed';

-- tolerant casts: callers say "ASAP", "around 2k", "2150.0"
CREATE OR REPLACE FUNCTION safe_int(t text) RETURNS int LANGUAGE plpgsql IMMUTABLE SET search_path = rentvoice, public AS $$
BEGIN
  IF t IS NULL OR btrim(t) = '' THEN RETURN NULL; END IF;
  RETURN round(regexp_replace(t, '[^0-9.]', '', 'g')::numeric)::int;
EXCEPTION WHEN others THEN RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION safe_date(t text) RETURNS date LANGUAGE plpgsql STABLE SET search_path = rentvoice, public AS $$
BEGIN
  IF t IS NULL OR btrim(t) = '' THEN RETURN NULL; END IF;
  RETURN t::date;
EXCEPTION WHEN others THEN RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION upsert_lead(a jsonb, call_id text, caller text) RETURNS leads LANGUAGE plpgsql SET search_path = rentvoice, public AS $$
DECLARE
  l leads;
  rent int;
  sc int;
BEGIN
  SELECT * INTO l FROM leads WHERE leads.call_id = upsert_lead.call_id AND upsert_lead.call_id IS NOT NULL ORDER BY id DESC LIMIT 1;
  IF NOT FOUND THEN
    INSERT INTO leads (call_id, source) VALUES (upsert_lead.call_id, coalesce(nullif_blank(a->>'source'), 'voice')) RETURNING * INTO l;
  END IF;
  UPDATE leads SET
    name = coalesce(nullif_blank(a->>'name'), name),
    phone = coalesce(nullif_blank(a->>'phone'), phone, nullif_blank(caller)),
    email = coalesce(lower(nullif_blank(a->>'email')), email),
    move_in = coalesce(safe_date(a->>'move_in_date'), move_in),
    budget = coalesce(nullif(safe_int(a->>'budget'), 0), nullif(safe_int(a->>'max_rent'), 0), budget),
    beds = coalesce(safe_int(a->>'bedrooms'), beds),
    occupants = coalesce(nullif(safe_int(a->>'occupants'), 0), occupants),
    pets = coalesce(nullif_blank(a->>'pets'), pets),
    monthly_income = coalesce(nullif(safe_int(a->>'monthly_income'), 0), monthly_income),
    listing_id = coalesce((SELECT id FROM listings WHERE id = upper(btrim(a->>'listing_id'))), listing_id),
    notes = coalesce(nullif_blank(a->>'notes'), notes),
    updated_at = now()
  WHERE id = l.id RETURNING * INTO l;
  SELECT listings.rent INTO rent FROM listings WHERE id = l.listing_id;
  sc := score_lead(l.monthly_income, coalesce(rent, l.budget), l.move_in, l.phone IS NOT NULL, l.email IS NOT NULL);
  UPDATE leads SET score = sc, tier = CASE WHEN sc >= 75 THEN 'hot' WHEN sc >= 50 THEN 'warm' ELSE 'cold' END
  WHERE id = l.id RETURNING * INTO l;
  RETURN l;
END $$;

-- book_viewing now supports video tours (for callers who can't come in person)
CREATE OR REPLACE FUNCTION tool_book(a jsonb, call_id text, caller text) RETURNS jsonb LANGUAGE plpgsql SET search_path = rentvoice, public AS $$
DECLARE
  lid text := upper(btrim(a->>'listing_id'));
  vtype text := CASE WHEN lower(coalesce(a->>'viewing_type', '')) LIKE '%video%' OR lower(coalesce(a->>'viewing_type', '')) LIKE '%virtual%' THEN 'video' ELSE 'in-person' END;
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
  INSERT INTO bookings (listing_id, lead_id, call_id, name, phone, email, starts_at, viewing_type)
    VALUES (lid, l.id, call_id, a->>'name', coalesce(nullif_blank(a->>'phone'), l.phone), coalesce(lower(nullif_blank(a->>'email')), l.email), ts, vtype)
    RETURNING * INTO b;
  UPDATE leads SET status = 'viewing', updated_at = now() WHERE id = l.id;
  RETURN jsonb_build_object('say', format('Booked: %s of %s at %s on %s (Austin time). Booking number %s. %s',
      CASE WHEN vtype = 'video' THEN 'a live video tour' ELSE 'an in-person viewing' END,
      li.title, to_char(ts AT TIME ZONE 'America/Chicago', 'HH12:MI AM'), to_char(ts AT TIME ZONE 'America/Chicago', 'FMDay, FMMonth FMDD'), 'HK' || lpad(b.id::text, 4, '0'),
      CASE WHEN vtype = 'video' THEN 'A video-call link will be emailed before the tour.' ELSE 'The agent will meet them at ' || li.address || '.' END),
    'booked', true, 'booking', to_jsonb(b), 'listing', jsonb_build_object('id', li.id, 'title', li.title, 'address', li.address), 'lead', to_jsonb(l));
EXCEPTION WHEN unique_violation THEN
  RETURN jsonb_build_object('say', 'Someone just took that time. Call check_viewing_slots again and offer another time.', 'booked', false);
END $$;

-- end-of-call: store the call; if the agent never saved a lead but the caller gave details, create it from the analysis
CREATE OR REPLACE FUNCTION save_call(c jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path = rentvoice, public AS $$
DECLARE
  sd jsonb := coalesce(c->'analysis'->'structuredData', '{}'::jsonb);
  created boolean := false;
BEGIN
  INSERT INTO calls (id, started_at, ended_at, duration_s, caller, channel, ended_reason, summary, transcript, recording_url, cost_usd, analysis)
  VALUES (c->>'id', (c->>'started_at')::timestamptz, (c->>'ended_at')::timestamptz, round((c->>'duration_s')::numeric)::int,
          nullif_blank(c->>'caller'), c->>'channel', c->>'ended_reason', c->>'summary', c->>'transcript', nullif_blank(c->>'recording_url'),
          (c->>'cost_usd')::numeric, c->'analysis')
  ON CONFLICT (id) DO UPDATE SET ended_at = excluded.ended_at, duration_s = excluded.duration_s, ended_reason = excluded.ended_reason,
    summary = excluded.summary, transcript = excluded.transcript, recording_url = excluded.recording_url, cost_usd = excluded.cost_usd,
    analysis = excluded.analysis;
  IF NOT EXISTS (SELECT 1 FROM leads WHERE call_id = c->>'id')
     AND coalesce(nullif_blank(sd->>'caller_name'), nullif_blank(sd->>'email'), nullif_blank(sd->>'phone')) IS NOT NULL THEN
    PERFORM upsert_lead(jsonb_build_object(
      'name', sd->>'caller_name', 'email', sd->>'email', 'phone', sd->>'phone', 'bedrooms', sd->>'bedrooms',
      'budget', sd->>'budget', 'move_in_date', sd->>'move_in_date', 'pets', sd->>'pets', 'occupants', sd->>'occupants',
      'monthly_income', sd->>'monthly_income', 'listing_id', sd->'listing_ids_discussed'->>0), c->>'id', c->>'caller');
    created := true;
  END IF;
  UPDATE leads SET notes = coalesce(notes, c->>'summary') WHERE call_id = c->>'id';
  RETURN jsonb_build_object('saved', true, 'lead_from_analysis', created,
                            'lead_id', (SELECT id FROM leads WHERE call_id = c->>'id' ORDER BY id DESC LIMIT 1));
END $$;

-- ---------- website endpoints ----------
CREATE OR REPLACE FUNCTION web_listings() RETURNS jsonb LANGUAGE sql STABLE SET search_path = rentvoice, public AS $$
  SELECT jsonb_agg(to_jsonb(l) || jsonb_build_object(
           'next_slot', (SELECT to_char(f.starts_at AT TIME ZONE 'America/Chicago', 'YYYY-MM-DD"T"HH24:MI') FROM free_slots(l.id, (now() AT TIME ZONE 'America/Chicago')::date, 7) f LIMIT 1),
           'viewings_booked', (SELECT count(*) FROM bookings b WHERE b.listing_id = l.id AND b.status = 'confirmed'),
           'interest', (SELECT count(*) FROM leads x WHERE x.listing_id = l.id)) ORDER BY l.id)
  FROM listings l
$$;

CREATE OR REPLACE FUNCTION web_slots(p_listing text, p_date text) RETURNS jsonb LANGUAGE sql STABLE SET search_path = rentvoice, public AS $$
  SELECT coalesce(jsonb_agg(jsonb_build_object('slot', to_char(f.starts_at AT TIME ZONE 'America/Chicago', 'YYYY-MM-DD"T"HH24:MI'),
                                               'day', to_char(f.starts_at AT TIME ZONE 'America/Chicago', 'Dy Mon DD'),
                                               'time', to_char(f.starts_at AT TIME ZONE 'America/Chicago', 'FMHH12:MI AM'))), '[]')
  FROM free_slots(upper(p_listing), greatest(coalesce(safe_date(p_date), current_date), (now() AT TIME ZONE 'America/Chicago')::date), 5) f
$$;

-- web form booking: same rules as the agent; one lead per form submission
CREATE OR REPLACE FUNCTION web_book(a jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path = rentvoice, public AS $$
DECLARE r jsonb;
BEGIN
  IF nullif_blank(a->>'website') IS NOT NULL THEN            -- honeypot field filled by bots
    RETURN jsonb_build_object('booked', false, 'say', 'Rejected.');
  END IF;
  IF nullif_blank(a->>'email') IS NULL AND nullif_blank(a->>'phone') IS NULL THEN
    RETURN jsonb_build_object('booked', false, 'say', 'Please add an email or phone number.');
  END IF;
  IF (SELECT count(*) FROM bookings WHERE call_id LIKE 'web-%' AND created_at > now() - interval '10 minutes') > 20 THEN
    RETURN jsonb_build_object('booked', false, 'say', 'Too many bookings right now. Please try again in a few minutes.');
  END IF;
  r := tool_book(a || '{"source":"web"}', 'web-' || gen_random_uuid(), NULL);
  RETURN r - 'lead';
END $$;

CREATE OR REPLACE FUNCTION set_lead_status(p_id int, p_status text) RETURNS jsonb LANGUAGE plpgsql SET search_path = rentvoice, public AS $$
BEGIN
  IF p_status NOT IN ('new', 'contacted', 'viewing', 'applied', 'leased', 'lost') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'bad status');
  END IF;
  UPDATE leads SET status = p_status, updated_at = now() WHERE id = p_id;
  RETURN jsonb_build_object('ok', FOUND);
END $$;

CREATE OR REPLACE FUNCTION mask_phone(t text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN t IS NULL THEN NULL ELSE '•••' || right(t, 4) END $$;
CREATE OR REPLACE FUNCTION mask_email(t text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN t IS NULL THEN NULL ELSE left(t, 2) || '•••@' || split_part(t, '@', 2) END $$;

CREATE OR REPLACE FUNCTION web_call(p_id text) RETURNS jsonb LANGUAGE sql STABLE SET search_path = rentvoice, public AS $$
  SELECT to_jsonb(c) - 'caller' - 'recording_url' || jsonb_build_object(
      'caller', mask_phone(c.caller),
      'has_recording', c.recording_url IS NOT NULL,
      'lead', (SELECT to_jsonb(l) - 'phone' - 'email' || jsonb_build_object('phone', mask_phone(l.phone), 'email', mask_email(l.email))
               FROM leads l WHERE l.call_id = c.id ORDER BY l.id DESC LIMIT 1),
      'bookings', coalesce((SELECT jsonb_agg(jsonb_build_object('id', b.id, 'starts_at', b.starts_at, 'viewing_type', b.viewing_type, 'listing_id', b.listing_id, 'title', li.title))
                            FROM bookings b JOIN listings li ON li.id = b.listing_id WHERE b.call_id = c.id), '[]'))
  FROM calls c WHERE c.id = p_id
$$;

-- console data: stats, charts, lists
CREATE OR REPLACE FUNCTION web_dashboard() RETURNS jsonb LANGUAGE sql STABLE SET search_path = rentvoice, public AS $$
SELECT jsonb_build_object(
  'generated_at', now(),
  'stats', jsonb_build_object(
     'calls', (SELECT count(*) FROM calls),
     'minutes', (SELECT round(coalesce(sum(duration_s), 0) / 60.0, 1) FROM calls),
     'avg_call_s', (SELECT round(avg(duration_s)) FROM calls),
     'cost_usd', (SELECT round(coalesce(sum(cost_usd), 0), 2) FROM calls),
     'leads', (SELECT count(*) FROM leads),
     'hot_leads', (SELECT count(*) FROM leads WHERE tier = 'hot'),
     'bookings', (SELECT count(*) FROM bookings WHERE status = 'confirmed'),
     'video_tours', (SELECT count(*) FROM bookings WHERE status = 'confirmed' AND viewing_type = 'video'),
     'listings_available', (SELECT count(*) FROM listings WHERE status = 'available'),
     'calls_with_lead_pct', (SELECT round(100.0 * count(DISTINCT l.call_id) / nullif((SELECT count(*) FROM calls), 0)) FROM leads l JOIN calls c ON c.id = l.call_id),
     'calls_with_booking_pct', (SELECT round(100.0 * count(DISTINCT b.call_id) / nullif((SELECT count(*) FROM calls), 0)) FROM bookings b JOIN calls c ON c.id = b.call_id)),
  'daily', (SELECT jsonb_agg(jsonb_build_object('day', d::date, 'calls', (SELECT count(*) FROM calls c WHERE (c.started_at AT TIME ZONE 'America/Chicago')::date = d::date),
                                                 'leads', (SELECT count(*) FROM leads l WHERE (l.created_at AT TIME ZONE 'America/Chicago')::date = d::date),
                                                 'bookings', (SELECT count(*) FROM bookings b WHERE (b.created_at AT TIME ZONE 'America/Chicago')::date = d::date)) ORDER BY d)
            FROM generate_series((now() AT TIME ZONE 'America/Chicago')::date - 13, (now() AT TIME ZONE 'America/Chicago')::date, interval '1 day') d),
  'tiers', (SELECT jsonb_object_agg(t, n) FROM (SELECT coalesce(tier, 'new') t, count(*) n FROM leads GROUP BY 1) x),
  'pipeline', (SELECT jsonb_object_agg(status, n) FROM (SELECT status, count(*) n FROM leads GROUP BY 1) x),
  'calls', coalesce((SELECT jsonb_agg(jsonb_build_object('id', c.id, 'started_at', c.started_at, 'duration_s', c.duration_s, 'channel', c.channel,
            'ended_reason', c.ended_reason, 'summary', c.summary, 'cost_usd', c.cost_usd, 'caller', mask_phone(c.caller),
            'has_recording', c.recording_url IS NOT NULL,
            'sentiment', c.analysis->'structuredData'->>'sentiment', 'success', c.analysis->>'successEvaluation',
            'booked', EXISTS (SELECT 1 FROM bookings b WHERE b.call_id = c.id),
            'lead_name', (SELECT l.name FROM leads l WHERE l.call_id = c.id ORDER BY l.id DESC LIMIT 1)) ORDER BY c.started_at DESC NULLS LAST)
            FROM (SELECT * FROM calls ORDER BY started_at DESC NULLS LAST LIMIT 100) c), '[]'),
  'leads', coalesce((SELECT jsonb_agg(to_jsonb(l) - 'phone' - 'email' - 'call_id' || jsonb_build_object('phone', mask_phone(l.phone), 'email', mask_email(l.email),
            'call_id', l.call_id, 'listing_title', li.title, 'listing_rent', li.rent) ORDER BY l.created_at DESC)
            FROM leads l LEFT JOIN listings li ON li.id = l.listing_id), '[]'),
  'bookings', coalesce((SELECT jsonb_agg(jsonb_build_object('id', b.id, 'starts_at', b.starts_at, 'status', b.status, 'name', b.name, 'viewing_type', b.viewing_type,
            'listing_id', b.listing_id, 'title', li.title, 'address', li.address, 'source', CASE WHEN b.call_id LIKE 'web-%' THEN 'web' ELSE 'voice' END) ORDER BY b.starts_at)
            FROM bookings b JOIN listings li ON li.id = b.listing_id WHERE b.starts_at > now() - interval '14 days'), '[]')
)
$$;
