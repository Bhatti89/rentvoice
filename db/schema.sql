-- RentVoice: data for the HarborKey Rentals voice agent (fictional company, Austin TX).
-- psql "postgresql:///rentvoice?host=/var/run/postgresql" -f schema.sql
CREATE SCHEMA IF NOT EXISTS rentvoice;
SET search_path TO rentvoice;

DROP TABLE IF EXISTS bookings, leads, calls, listings CASCADE;
DROP FUNCTION IF EXISTS free_slots, search_listings, score_lead;

CREATE TABLE listings (
  id              text PRIMARY KEY,           -- e.g. HK-101
  title           text NOT NULL,
  neighborhood    text NOT NULL,
  address         text NOT NULL,
  type            text NOT NULL,              -- studio | apartment | townhouse | house
  beds            int  NOT NULL,              -- 0 = studio
  baths           numeric(2,1) NOT NULL,
  sqft            int  NOT NULL,
  rent            int  NOT NULL,              -- USD / month
  deposit         int  NOT NULL,
  available_from  date NOT NULL,
  pets            text NOT NULL,              -- none | cats | cats & dogs
  pet_fee         int  NOT NULL DEFAULT 0,    -- USD / month
  parking         text NOT NULL,
  laundry         text NOT NULL,
  furnished       boolean NOT NULL DEFAULT false,
  utilities       text NOT NULL,
  amenities       text[] NOT NULL DEFAULT '{}',
  description     text NOT NULL,
  status          text NOT NULL DEFAULT 'available'
);

CREATE TABLE calls (
  id            text PRIMARY KEY,             -- Vapi call id
  started_at    timestamptz,
  ended_at      timestamptz,
  duration_s    int,
  caller        text,
  channel       text,                         -- phone | web
  ended_reason  text,
  summary       text,
  transcript    text,
  recording_url text,
  cost_usd      numeric(8,4),
  analysis      jsonb,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE leads (
  id              serial PRIMARY KEY,
  created_at      timestamptz NOT NULL DEFAULT now(),
  call_id         text,
  name            text,
  phone           text,
  email           text,
  move_in         date,
  budget          int,
  beds            int,
  occupants       int,
  pets            text,
  monthly_income  int,
  listing_id      text REFERENCES listings,
  score           int,                        -- 0-100
  tier            text,                       -- hot | warm | cold
  notes           text,
  status          text NOT NULL DEFAULT 'new' -- new | contacted | viewing | applied | lost
);

CREATE TABLE bookings (
  id          serial PRIMARY KEY,
  created_at  timestamptz NOT NULL DEFAULT now(),
  listing_id  text NOT NULL REFERENCES listings,
  lead_id     int REFERENCES leads,
  call_id     text,
  name        text NOT NULL,
  phone       text,
  email       text,
  starts_at   timestamptz NOT NULL,
  status      text NOT NULL DEFAULT 'confirmed', -- confirmed | cancelled | done | no-show
  UNIQUE (listing_id, starts_at)                 -- a slot can't be double-booked
);
CREATE INDEX ON bookings (starts_at);
CREATE INDEX ON leads (created_at);

-- Viewing slots: Mon-Fri 10:00-17:30, Sat 11:00-14:30, every 30 min (Austin time),
-- minus booked ones, at least 2 hours from now.
CREATE FUNCTION free_slots(p_listing text, p_from date, p_days int DEFAULT 3)
RETURNS TABLE (starts_at timestamptz, label text) LANGUAGE sql STABLE SET search_path = rentvoice, public AS $$
  WITH days AS (
    SELECT d::date AS d FROM generate_series(p_from, p_from + (p_days - 1), interval '1 day') d
  ), slots AS (
    SELECT t AT TIME ZONE 'America/Chicago' AS ts
    FROM days, generate_series(d + time '10:00', d + time '17:30', interval '30 min') t
    WHERE extract(isodow FROM d) BETWEEN 1 AND 5
    UNION ALL
    SELECT t AT TIME ZONE 'America/Chicago'
    FROM days, generate_series(d + time '11:00', d + time '14:30', interval '30 min') t
    WHERE extract(isodow FROM d) = 6
  )
  SELECT s.ts, to_char(s.ts AT TIME ZONE 'America/Chicago', 'Dy Mon DD, HH12:MI AM')
  FROM slots s
  WHERE s.ts > now() + interval '2 hours'
    AND NOT EXISTS (SELECT 1 FROM bookings b WHERE b.listing_id = p_listing AND b.starts_at = s.ts AND b.status = 'confirmed')
  ORDER BY s.ts
$$;

-- Listing search used by the agent. NULL arguments mean "any".
CREATE FUNCTION search_listings(p_beds int, p_max_rent int, p_neighborhood text, p_pets text, p_move_in date)
RETURNS SETOF listings LANGUAGE sql STABLE SET search_path = rentvoice, public AS $$
  SELECT * FROM listings l
  WHERE l.status = 'available'
    AND (p_beds IS NULL OR l.beds = p_beds OR (p_beds >= 3 AND l.beds >= 3))
    AND (p_max_rent IS NULL OR l.rent <= p_max_rent * 1.05)
    AND (p_neighborhood IS NULL OR l.neighborhood ILIKE '%' || p_neighborhood || '%')
    AND (p_pets IS NULL OR p_pets = 'none' OR (p_pets = 'cat' AND l.pets <> 'none') OR (p_pets = 'dog' AND l.pets = 'cats & dogs'))
    AND (p_move_in IS NULL OR l.available_from <= p_move_in + 14)
  ORDER BY abs(coalesce(p_max_rent, l.rent) - l.rent), l.rent
  LIMIT 3
$$;

-- Lead score: affordability (income >= 3x rent), timing, completeness.
CREATE FUNCTION score_lead(p_income int, p_rent int, p_move_in date, p_has_phone boolean, p_has_email boolean)
RETURNS int LANGUAGE sql IMMUTABLE SET search_path = rentvoice, public AS $$
  SELECT least(100, greatest(0,
      CASE WHEN p_income IS NULL OR p_rent IS NULL THEN 20
           WHEN p_income >= 3 * p_rent THEN 45
           WHEN p_income >= 2.5 * p_rent THEN 25 ELSE 5 END
    + CASE WHEN p_move_in IS NULL THEN 10
           WHEN p_move_in <= current_date + 30 THEN 35
           WHEN p_move_in <= current_date + 60 THEN 22 ELSE 10 END
    + CASE WHEN p_has_phone THEN 12 ELSE 0 END
    + CASE WHEN p_has_email THEN 8 ELSE 0 END))
$$;
