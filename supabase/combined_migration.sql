-- ============================================================
-- Git City — Initial Schema
-- ============================================================

-- 1. developers — one row per GitHub user
create table if not exists developers (
  id            bigint generated always as identity primary key,
  github_login  text    not null unique,
  github_id     bigint,
  name          text,
  avatar_url    text,
  bio           text,
  contributions int     not null default 0,
  public_repos  int     not null default 0,
  total_stars   int     not null default 0,
  primary_language text,
  top_repos     jsonb   not null default '[]'::jsonb,
  rank          int,
  fetched_at    timestamptz not null default now(),
  created_at    timestamptz not null default now()
);

create index if not exists idx_developers_rank on developers (rank);
create index if not exists idx_developers_login on developers (github_login);
create index if not exists idx_developers_contributions on developers (contributions desc);
create index if not exists idx_developers_fetched_at on developers (fetched_at);

-- 2. add_requests — rate limiting table
create table if not exists add_requests (
  id          bigint generated always as identity primary key,
  ip_hash     text        not null,
  created_at  timestamptz not null default now()
);

create index if not exists idx_add_requests_ip_created on add_requests (ip_hash, created_at);

-- 3. city_stats — singleton for global stats
create table if not exists city_stats (
  id                  int  primary key default 1 check (id = 1),
  total_developers    int  not null default 0,
  total_contributions bigint not null default 0,
  updated_at          timestamptz not null default now()
);

-- seed singleton
insert into city_stats (id) values (1) on conflict do nothing;

-- 4. RLS — public read for developers and city_stats
alter table developers   enable row level security;
alter table city_stats   enable row level security;
alter table add_requests enable row level security;

create policy "Public read developers"
  on developers for select
  using (true);

create policy "Public read city_stats"
  on city_stats for select
  using (true);

-- add_requests: no public access (server-side only via service role)

-- 5. recalculate_ranks() — reorders all devs by contributions DESC
create or replace function recalculate_ranks()
returns void
language plpgsql
security definer
as $$
begin
  with ranked as (
    select id, row_number() over (order by contributions desc, github_login asc) as new_rank
    from developers
  )
  update developers d
  set rank = r.new_rank
  from ranked r
  where d.id = r.id;

  update city_stats
  set total_developers    = (select count(*) from developers),
      total_contributions = (select coalesce(sum(contributions), 0) from developers),
      updated_at          = now()
  where id = 1;
end;
$$;


-- ============================================================
-- Git City — Add claimed columns for GitHub OAuth
-- ============================================================

alter table developers
  add column if not exists claimed      boolean      not null default false,
  add column if not exists claimed_by   uuid         references auth.users(id),
  add column if not exists fetch_priority int        not null default 0,
  add column if not exists claimed_at   timestamptz;

create index if not exists idx_developers_claimed
  on developers (claimed) where claimed = true;


-- Items catalog
create table items (
  id              text primary key,
  category        text not null,           -- 'effect' | 'structure' | 'identity'
  name            text not null,
  description     text,
  price_usd_cents int not null,
  price_brl_cents int not null,
  is_active       boolean default true,
  metadata        jsonb default '{}',
  created_at      timestamptz default now()
);

-- Purchases (one-time, permanent)
create table purchases (
  id              uuid primary key default gen_random_uuid(),
  developer_id    bigint not null references developers(id),
  item_id         text not null references items(id),
  provider        text not null,           -- 'stripe' | 'abacatepay'
  provider_tx_id  text unique,
  amount_cents    int not null,
  currency        text not null,           -- 'usd' | 'brl'
  status          text not null default 'pending',
  created_at      timestamptz default now()
);

create index idx_purchases_dev on purchases(developer_id, status);
create index idx_purchases_provider on purchases(provider_tx_id);
-- Prevent duplicate completed purchases for same item
create unique index idx_purchases_unique_completed
  on purchases(developer_id, item_id) where status = 'completed';

-- Developer customizations (config per item, e.g. color choice)
create table developer_customizations (
  id            uuid primary key default gen_random_uuid(),
  developer_id  bigint not null references developers(id),
  item_id       text not null references items(id),
  config        jsonb not null default '{}',
  updated_at    timestamptz default now(),
  unique (developer_id, item_id)
);

-- RLS
alter table items enable row level security;
alter table purchases enable row level security;
alter table developer_customizations enable row level security;

create policy "Public read items" on items for select using (true);
create policy "Public read purchases" on purchases for select using (true);
create policy "Public read customizations" on developer_customizations for select using (true);

-- Seed: item catalog
insert into items (id, category, name, description, price_usd_cents, price_brl_cents, metadata) values
  ('neon_outline',    'effect',    'Neon Outline',    'Glowing outline on building edges',         200, 990, '{}'),
  ('particle_aura',   'effect',    'Particle Aura',   'Floating particles around the building',    300, 1490, '{}'),
  ('spotlight',       'effect',    'Spotlight',        'Spotlight beam pointing to the sky',        150, 790, '{}'),
  ('rooftop_fire',    'effect',    'Rooftop Fire',    'Stylized flames on the rooftop',            200, 990, '{}'),
  ('helipad',         'structure', 'Helipad',         'Helicopter landing pad on top',             100, 490, '{}'),
  ('antenna_array',   'structure', 'Antenna Array',   'Multiple antennas on the rooftop',          100, 490, '{}'),
  ('rooftop_garden',  'structure', 'Rooftop Garden',  'Green rooftop with trees',                  150, 790, '{}'),
  ('spire',           'structure', 'Spire',           'Empire State-style spire on top',           200, 990, '{}'),
  ('custom_color',    'identity',  'Custom Color',    'Choose your building color',                150, 790, '{"default_color": "#c8e64a"}'),
  ('billboard',       'identity',  'Billboard',       'Logo or image on the building side',        300, 1490, '{}'),
  ('flag',            'identity',  'Flag',            'Custom flag on the rooftop',                100, 490, '{}');


-- ============================================================
-- Git City — pg_cron: recalculate ranks every 30 minutes
-- ============================================================
-- Requires pg_cron extension (enabled by default on Supabase)

-- Enable pg_cron if not already
create extension if not exists pg_cron with schema pg_catalog;

-- Schedule rank recalculation every 30 minutes
select cron.schedule(
  'recalculate-ranks',
  '*/30 * * * *',
  'select recalculate_ranks()'
);


-- Tighten RLS: purchases and customizations should NOT be world-readable.
-- All API routes use getSupabaseAdmin() (service role) so they bypass RLS.

-- purchases: drop public read, allow only owner
drop policy "Public read purchases" on purchases;

create policy "Owner reads own purchases" on purchases
  for select using (
    auth.uid() is not null
    and developer_id in (
      select id from developers where claimed_by = auth.uid()
    )
  );

-- developer_customizations: drop public read, allow only owner
drop policy "Public read customizations" on developer_customizations;

create policy "Owner reads own customizations" on developer_customizations
  for select using (
    auth.uid() is not null
    and developer_id in (
      select id from developers where claimed_by = auth.uid()
    )
  );


-- Reprice all items: lower entry barrier, clearer tier structure
-- Tier 1 (Entry  $0.75 / R$3.90): simple structures
-- Tier 2 (Core   $1.00 / R$4.90): effects + identity
-- Tier 3 (Premium$1.50 / R$7.90): top-tier effect
-- Tier 4 (Stack  $2.00 / R$9.90): billboard (multi-buy)

-- Entry tier: $0.75 / R$3.90
update items set price_usd_cents = 75,  price_brl_cents = 390 where id = 'helipad';
update items set price_usd_cents = 75,  price_brl_cents = 390 where id = 'antenna_array';
update items set price_usd_cents = 75,  price_brl_cents = 390 where id = 'rooftop_garden';

-- Core tier: $1.00 / R$4.90
update items set price_usd_cents = 100, price_brl_cents = 490 where id = 'spotlight';
update items set price_usd_cents = 100, price_brl_cents = 490 where id = 'custom_color';
update items set price_usd_cents = 100, price_brl_cents = 490 where id = 'neon_outline';
update items set price_usd_cents = 100, price_brl_cents = 490 where id = 'rooftop_fire';
update items set price_usd_cents = 100, price_brl_cents = 490 where id = 'spire';

-- Premium tier: $1.50 / R$7.90
update items set price_usd_cents = 150, price_brl_cents = 790 where id = 'particle_aura';

-- Stackable tier: $2.00 / R$9.90
update items set price_usd_cents = 200, price_brl_cents = 990 where id = 'billboard';


-- ============================================================
-- Git City v2 — Achievements, Social Interactions, Activity Feed
-- ============================================================

-- 1. Extend developers table
alter table developers add column if not exists kudos_count int not null default 0;
alter table developers add column if not exists visit_count int not null default 0;
alter table developers add column if not exists referred_by text;
alter table developers add column if not exists referral_count int not null default 0;

-- 2. Extend purchases table for gifts
alter table purchases add column if not exists gifted_to bigint references developers(id);

-- Drop the old unique index and recreate to allow gifts
-- Old: unique on (developer_id, item_id) where status = 'completed'
-- New: unique on (developer_id, item_id, coalesce(gifted_to, 0)) where status = 'completed'
drop index if exists idx_purchases_unique_completed;
create unique index idx_purchases_unique_completed
  on purchases(developer_id, item_id, coalesce(gifted_to, 0)) where status = 'completed';

-- 3. Achievements catalog (static)
create table if not exists achievements (
  id              text primary key,
  category        text not null,          -- 'commits' | 'repos' | 'stars' | 'social' | 'kudos' | 'gifts_sent' | 'gifts_received'
  name            text not null,
  description     text not null,
  threshold       int not null,
  tier            text not null,          -- 'bronze' | 'silver' | 'gold' | 'diamond'
  reward_type     text not null,          -- 'unlock_item' | 'exclusive_badge'
  reward_item_id  text references items(id),
  sort_order      int not null
);

alter table achievements enable row level security;
drop policy if exists "Public read achievements" on achievements;
create policy "Public read achievements" on achievements for select using (true);

-- 4. Developer achievements (per-dev unlocks)
create table if not exists developer_achievements (
  developer_id    bigint not null references developers(id),
  achievement_id  text not null references achievements(id),
  unlocked_at     timestamptz not null default now(),
  seen            boolean not null default false,
  primary key (developer_id, achievement_id)
);

create index if not exists idx_dev_achievements_dev on developer_achievements(developer_id);

alter table developer_achievements enable row level security;
drop policy if exists "Public read developer_achievements" on developer_achievements;
create policy "Public read developer_achievements" on developer_achievements for select using (true);

-- 5. Developer kudos (daily, one per pair per day)
create table if not exists developer_kudos (
  giver_id      bigint not null references developers(id),
  receiver_id   bigint not null references developers(id),
  given_date    date not null default current_date,
  created_at    timestamptz not null default now(),
  primary key (giver_id, receiver_id, given_date)
);

create index if not exists idx_kudos_giver_date on developer_kudos(giver_id, given_date);
create index if not exists idx_kudos_receiver on developer_kudos(receiver_id);

alter table developer_kudos enable row level security;
-- Public read for kudos (to show "you already gave kudos today")
drop policy if exists "Public read kudos" on developer_kudos;
create policy "Public read kudos" on developer_kudos for select using (true);

-- 6. Building visits (daily, one per visitor per building per day)
create table if not exists building_visits (
  visitor_id    bigint not null references developers(id),
  building_id   bigint not null references developers(id),
  visit_date    date not null default current_date,
  created_at    timestamptz not null default now(),
  primary key (visitor_id, building_id, visit_date)
);

create index if not exists idx_visits_building on building_visits(building_id);
create index if not exists idx_visits_visitor_date on building_visits(visitor_id, visit_date);

alter table building_visits enable row level security;
drop policy if exists "Public read visits" on building_visits;
create policy "Public read visits" on building_visits for select using (true);

-- 7. Activity feed (event log)
create table if not exists activity_feed (
  id          uuid primary key default gen_random_uuid(),
  event_type  text not null,
  actor_id    bigint references developers(id),
  target_id   bigint references developers(id),
  metadata    jsonb default '{}',
  created_at  timestamptz not null default now()
);

create index if not exists idx_feed_created on activity_feed(created_at desc);
create index if not exists idx_feed_actor on activity_feed(actor_id, created_at desc);

alter table activity_feed enable row level security;
drop policy if exists "Public read feed" on activity_feed;
create policy "Public read feed" on activity_feed for select using (true);

-- 8. SQL functions for atomic counter increments

create or replace function increment_kudos_count(target_dev_id bigint)
returns void
language plpgsql
security definer
as $$
begin
  update developers
  set kudos_count = kudos_count + 1
  where id = target_dev_id;
end;
$$;

create or replace function increment_visit_count(target_dev_id bigint)
returns void
language plpgsql
security definer
as $$
begin
  update developers
  set visit_count = visit_count + 1
  where id = target_dev_id;
end;
$$;

create or replace function increment_referral_count(referrer_dev_id bigint)
returns void
language plpgsql
security definer
as $$
begin
  update developers
  set referral_count = referral_count + 1
  where id = referrer_dev_id;
end;
$$;

-- 9. Seed achievements catalog (22 milestones)
-- Note: grinder uses reward_item_id = null here because neon_trim is created in migration 008.
-- Migration 008 updates grinder's reward_item_id to 'neon_trim' after inserting the item.

-- Commits (contributions)
insert into achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order) values
  ('first_push',  'commits', 'First Push',  'Make your first contribution',              1,     'bronze',  'unlock_item',     'flag',            1),
  ('committed',   'commits', 'Committed',   'Reach 100 contributions',                   100,   'bronze',  'unlock_item',     'custom_color',    2),
  ('grinder',     'commits', 'Grinder',     'Reach 500 contributions',                   500,   'silver',  'unlock_item',     null,              3),
  ('machine',     'commits', 'Machine',     'Reach 1,000 contributions',                 1000,  'gold',    'exclusive_badge',  null,              4),
  ('legend',      'commits', 'Legend',      'Reach 5,000 contributions',                 5000,  'diamond', 'exclusive_badge',  null,              5),
  ('god_mode',    'commits', 'God Mode',    'Reach 10,000 contributions',                10000, 'diamond', 'exclusive_badge',  null,              6)
on conflict (id) do nothing;

-- Repos (public_repos)
insert into achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order) values
  ('builder',     'repos',   'Builder',     'Have 5 public repositories',                5,     'bronze',  'unlock_item',     'antenna_array',   7),
  ('architect',   'repos',   'Architect',   'Have 20 public repositories',               20,    'silver',  'unlock_item',     'rooftop_garden',  8),
  ('factory',     'repos',   'Factory',     'Have 50 public repositories',               50,    'gold',    'exclusive_badge',  null,              9)
on conflict (id) do nothing;

-- Stars (total_stars)
insert into achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order) values
  ('rising_star', 'stars',   'Rising Star', 'Collect 10 stars across repos',             10,    'bronze',  'unlock_item',     'spotlight',       10),
  ('popular',     'stars',   'Popular',     'Collect 100 stars across repos',            100,   'gold',    'exclusive_badge',  null,              11),
  ('famous',      'stars',   'Famous',      'Collect 1,000 stars across repos',          1000,  'diamond', 'exclusive_badge',  null,              12)
on conflict (id) do nothing;

-- Social (referrals)
insert into achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order) values
  ('recruiter',   'social',  'Recruiter',   'Refer 3 developers to Git City',            3,     'bronze',  'unlock_item',     'helipad',         13),
  ('influencer',  'social',  'Influencer',  'Refer 10 developers to Git City',           10,    'gold',    'exclusive_badge',  null,              14),
  ('mayor',       'social',  'Mayor',       'Refer 50 developers to Git City',           50,    'diamond', 'exclusive_badge',  null,              15)
on conflict (id) do nothing;

-- Gifts sent
insert into achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order) values
  ('generous',       'gifts_sent',     'Generous',       'Send your first gift',          1,     'bronze',  'exclusive_badge',  null,             16),
  ('patron',         'gifts_sent',     'Patron',         'Send 5 gifts',                  5,     'silver',  'exclusive_badge',  null,             17),
  ('philanthropist', 'gifts_sent',     'Philanthropist', 'Send 10 gifts',                 10,    'gold',    'exclusive_badge',  null,             18)
on conflict (id) do nothing;

-- Gifts received
insert into achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order) values
  ('gifted',   'gifts_received', 'Gifted',   'Receive your first gift',                   1,     'bronze',  'exclusive_badge',  null,             19),
  ('beloved',  'gifts_received', 'Beloved',  'Receive 5 gifts',                           5,     'silver',  'exclusive_badge',  null,             20),
  ('icon',     'gifts_received', 'Icon',     'Receive 10 gifts',                          10,    'gold',    'exclusive_badge',  null,             21)
on conflict (id) do nothing;

-- Kudos received
insert into achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order) values
  ('appreciated', 'kudos',  'Appreciated', 'Receive 50 kudos',                            50,    'bronze',  'exclusive_badge',  null,             22),
  ('admired',     'kudos',  'Admired',     'Receive 500 kudos',                            500,   'silver',  'exclusive_badge',  null,             23),
  ('legendary',   'kudos',  'Legendary',   'Receive 5,000 kudos',                          5000,  'gold',    'exclusive_badge',  null,             24)
on conflict (id) do nothing;


-- ============================================================
-- Git City v2 — Item Catalog Update: Zones + New Items
-- ============================================================

-- 1. Add zone column to items
alter table items add column if not exists zone text;

-- 2. Set zones on existing items
update items set zone = 'crown' where id in ('flag', 'helipad', 'spire');
update items set zone = 'roof'  where id in ('antenna_array', 'rooftop_garden', 'rooftop_fire');
update items set zone = 'aura'  where id in ('neon_outline', 'particle_aura', 'spotlight');
update items set zone = 'faces' where id in ('custom_color', 'billboard');

-- 3. Retire neon_outline and particle_aura (keep purchase data intact)
update items set is_active = false where id in ('neon_outline', 'particle_aura');

-- 4. Insert new items

-- Crown zone
insert into items (id, category, name, description, price_usd_cents, price_brl_cents, zone, metadata) values
  ('satellite_dish', 'structure', 'Satellite Dish', 'Large dish with iconic silhouette',                          150, 790, 'crown', '{}'),
  ('crown_item',     'structure', 'Crown',          'Pixelated gold crown with strong glow',                      300, 1490, 'crown', '{}')
on conflict (id) do nothing;

-- Roof zone
insert into items (id, category, name, description, price_usd_cents, price_brl_cents, zone, metadata) values
  ('pool_party',     'structure', 'Pool Party',     'Bright blue pool with pixelated lounge chairs',              200, 990, 'roof', '{}')
on conflict (id) do nothing;

-- Aura zone — neon_trim replaces neon_outline
insert into items (id, category, name, description, price_usd_cents, price_brl_cents, zone, metadata) values
  ('neon_trim',      'effect',    'Neon Trim',      'Thick neon bars on building edges, pulses gently',           100, 490, 'aura', '{}'),
  ('hologram_ring',  'effect',    'Hologram Ring',   'Translucent ring rotating slowly around building',          200, 990, 'aura', '{}'),
  ('lightning_aura', 'effect',    'Lightning Aura',  'Electric bolts crackling with intermittent flash',          300, 1490, 'aura', '{}')
on conflict (id) do nothing;

-- Faces zone
insert into items (id, category, name, description, price_usd_cents, price_brl_cents, zone, metadata) values
  ('led_banner',     'identity',  'LED Banner',     'Scrolling text marquee on building facade',                  250, 1290, 'faces', '{}')
on conflict (id) do nothing;

-- 5. Update existing item descriptions and prices to match v2 catalog
update items set price_usd_cents = 100, price_brl_cents = 490, zone = 'aura'
  where id = 'spotlight';
update items set price_usd_cents = 100, price_brl_cents = 490, zone = 'faces'
  where id = 'custom_color';
update items set price_usd_cents = 100, price_brl_cents = 490, zone = 'roof'
  where id = 'rooftop_fire';
update items set price_usd_cents = 100, price_brl_cents = 490, zone = 'roof'
  where id = 'rooftop_garden';
update items set price_usd_cents = 75,  price_brl_cents = 390, zone = 'crown'
  where id = 'helipad';
update items set price_usd_cents = 75,  price_brl_cents = 390, zone = 'roof'
  where id = 'antenna_array';
update items set price_usd_cents = 100, price_brl_cents = 490, zone = 'crown'
  where id = 'spire';
update items set price_usd_cents = 200, price_brl_cents = 990, zone = 'faces'
  where id = 'billboard';

-- 6. Update achievement references for neon_trim (replacing neon_outline)
update achievements set reward_item_id = 'neon_trim' where id = 'grinder';


-- Building Generation v2: expanded developer profile fields
-- Run manually in Supabase SQL Editor

ALTER TABLE developers ADD COLUMN IF NOT EXISTS contributions_total int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS contribution_years int[] DEFAULT '{}';
ALTER TABLE developers ADD COLUMN IF NOT EXISTS total_prs int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS total_reviews int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS total_issues int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS repos_contributed_to int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS followers int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS following int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS organizations_count int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS account_created_at timestamptz;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS current_streak int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS longest_streak int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS active_days_last_year int DEFAULT 0;
ALTER TABLE developers ADD COLUMN IF NOT EXISTS language_diversity int DEFAULT 0;

CREATE INDEX IF NOT EXISTS idx_developers_contributions_total ON developers (contributions_total DESC);

-- Updated ranking: use contributions_total when available, fallback to contributions
-- Run this AFTER some devs have been re-fetched with v2 data
CREATE OR REPLACE FUNCTION recalculate_ranks()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
  WITH ranked AS (
    SELECT id, row_number() OVER (
      ORDER BY CASE WHEN contributions_total > 0 THEN contributions_total ELSE contributions END DESC,
      github_login ASC
    ) AS new_rank
    FROM developers
  )
  UPDATE developers d
  SET rank = r.new_rank
  FROM ranked r
  WHERE d.id = r.id;

  UPDATE city_stats
  SET total_developers = (SELECT count(*) FROM developers),
      total_contributions = (SELECT coalesce(sum(contributions), 0) FROM developers),
      updated_at = now()
  WHERE id = 1;
END;
$$;


-- Sky Ads catalog (moves from hardcoded to DB)
create table sky_ads (
  id text primary key,
  brand text not null,
  text text not null,
  description text,
  color text not null default '#f8d880',
  bg_color text not null default '#1a1018',
  link text,
  vehicle text not null default 'plane' check (vehicle in ('plane', 'blimp')),
  priority integer not null default 50,
  active boolean not null default true,
  starts_at timestamptz,
  ends_at timestamptz,
  created_at timestamptz not null default now()
);

-- Ad events (impressions + clicks in one table, type column)
create table sky_ad_events (
  id bigint generated always as identity primary key,
  ad_id text not null references sky_ads(id),
  event_type text not null check (event_type in ('impression', 'click', 'cta_click')),
  ip_hash text,
  user_agent text,
  created_at timestamptz not null default now()
);

-- Indexes
create index idx_sky_ad_events_ad_id on sky_ad_events(ad_id);
create index idx_sky_ad_events_created on sky_ad_events(created_at);
create index idx_sky_ad_events_type on sky_ad_events(ad_id, event_type);

-- Daily aggregate materialized view (fast dashboard queries)
create materialized view sky_ad_daily_stats as
select
  ad_id,
  date_trunc('day', created_at)::date as day,
  count(*) filter (where event_type = 'impression') as impressions,
  count(*) filter (where event_type = 'click') as clicks,
  count(*) filter (where event_type = 'cta_click') as cta_clicks
from sky_ad_events
group by ad_id, date_trunc('day', created_at)::date;

create unique index idx_sky_ad_daily_stats on sky_ad_daily_stats(ad_id, day);

-- RLS: public read for active ads, insert events via service role only
alter table sky_ads enable row level security;
alter table sky_ad_events enable row level security;

create policy "Public can read active ads"
  on sky_ads for select using (active = true and (starts_at is null or starts_at <= now()) and (ends_at is null or ends_at > now()));

-- No policies on sky_ad_events: RLS blocks all anon/authenticated access.
-- Only service role (used by our API routes) can insert/read, bypassing RLS.

-- Helper function to refresh the materialized view (called from API)
create or replace function refresh_sky_ad_stats()
returns void language plpgsql security definer as $$
begin
  refresh materialized view concurrently sky_ad_daily_stats;
end;
$$;

-- Seed default ads
insert into sky_ads (id, brand, text, description, color, bg_color, link, vehicle, priority) values
  ('gitcity', 'Git City', 'THEGITCITY.COM ★ YOUR CODE, YOUR CITY ★ THEGITCITY.COM', 'A city built from GitHub contributions. Search your username and find your building among thousands of developers.', '#f8d880', '#1a1018', 'https://thegitcity.com', 'plane', 100),
  ('samuel', 'Samuel Rizzon', 'HEY, I BUILD THIS! → SAMUELRIZZON.DEV', 'Full-stack dev who builds weird and cool stuff. This city is one of them.', '#c8e64a', '#1a1018', 'https://www.samuelrizzon.dev/en.html', 'plane', 90),
  ('build', 'ReplyOS', 'YOUR AI COPILOT TO GROW ON X', 'I grew +1.2k followers and 1M views in 3 weeks using ReplyOS. Viral library, lead radar, post writer, auto-replies. Your AI copilot to grow on X.', '#ffffff', '#2a1838', 'https://reply-os.com', 'blimp', 80),
  ('advertise', 'Sky Ads', 'ADD YOUR AD HERE', 'Want your brand flying over Git City? Planes, blimps, your colors. Get in touch!', '#f8d880', '#1a1018', 'mailto:samuelrizzondev@gmail.com?subject=Git%20City%20Sky%20Ad', 'plane', 10);


-- ============================================================
-- Raise achievement thresholds (old values were too easy)
-- ============================================================

-- Item-unlock achievements
-- first_push stays at 1 (free Flag bait to get users into the shop)
update achievements set threshold = 1000  where id = 'committed';    -- was 100
update achievements set threshold = 2500  where id = 'grinder';      -- was 500
update achievements set threshold = 25    where id = 'builder';      -- was 5
update achievements set threshold = 75    where id = 'architect';    -- was 20
update achievements set threshold = 100   where id = 'rising_star';  -- was 10
update achievements set threshold = 10    where id = 'recruiter';    -- was 3

-- Badge-only achievements (keep progression feeling earned)
update achievements set threshold = 5000  where id = 'machine';      -- was 1,000
update achievements set threshold = 15000 where id = 'legend';       -- was 5,000
update achievements set threshold = 30000 where id = 'god_mode';     -- was 10,000
update achievements set threshold = 150   where id = 'factory';      -- was 50
update achievements set threshold = 500   where id = 'popular';      -- was 100
update achievements set threshold = 5000  where id = 'famous';       -- was 1,000
update achievements set threshold = 30    where id = 'influencer';   -- was 10
update achievements set threshold = 100   where id = 'mayor';        -- was 50

-- Also update descriptions to reflect new thresholds
update achievements set description = 'Reach 1,000 contributions'         where id = 'committed';
update achievements set description = 'Reach 2,500 contributions'         where id = 'grinder';
update achievements set description = 'Have 25 public repositories'       where id = 'builder';
update achievements set description = 'Have 75 public repositories'       where id = 'architect';
update achievements set description = 'Collect 100 stars across repos'    where id = 'rising_star';
update achievements set description = 'Refer 10 developers to Git City'  where id = 'recruiter';
update achievements set description = 'Reach 5,000 contributions'         where id = 'machine';
update achievements set description = 'Reach 15,000 contributions'        where id = 'legend';
update achievements set description = 'Reach 30,000 contributions'        where id = 'god_mode';
update achievements set description = 'Have 150 public repositories'      where id = 'factory';
update achievements set description = 'Collect 500 stars across repos'    where id = 'popular';
update achievements set description = 'Collect 5,000 stars across repos'  where id = 'famous';
update achievements set description = 'Refer 30 developers to Git City'  where id = 'influencer';
update achievements set description = 'Refer 100 developers to Git City' where id = 'mayor';


-- Add github_login to sky_ad_events so we know which logged-in user
-- triggered the event (nullable — anonymous visitors won't have it).
alter table sky_ad_events add column github_login text;

create index idx_sky_ad_events_login on sky_ad_events(github_login)
  where github_login is not null;


-- Sky Ads self-service purchase flow columns
ALTER TABLE sky_ads ADD COLUMN IF NOT EXISTS purchaser_email TEXT;
ALTER TABLE sky_ads ADD COLUMN IF NOT EXISTS stripe_session_id TEXT;
ALTER TABLE sky_ads ADD COLUMN IF NOT EXISTS plan_id TEXT;
ALTER TABLE sky_ads ADD COLUMN IF NOT EXISTS tracking_token TEXT UNIQUE;


-- 013_building_ads.sql
-- Expand sky_ads vehicle column to support building ad formats

-- Drop existing CHECK constraint and recreate with new vehicle types
ALTER TABLE sky_ads DROP CONSTRAINT IF EXISTS sky_ads_vehicle_check;
ALTER TABLE sky_ads ADD CONSTRAINT sky_ads_vehicle_check
  CHECK (vehicle IN ('plane', 'blimp', 'billboard', 'rooftop_sign', 'led_wrap'));


-- ============================================================
-- 014: Streak System
-- Adds app streak columns, checkin/freeze tables, RPCs,
-- streak achievements, and streak_freeze consumable item.
-- ============================================================

-- ─── 1. New columns on developers ──────────────────────────
ALTER TABLE developers
  ADD COLUMN IF NOT EXISTS app_streak              int     DEFAULT 0,
  ADD COLUMN IF NOT EXISTS app_longest_streak      int     DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_checkin_date       date    NULL,
  ADD COLUMN IF NOT EXISTS streak_freezes_available int    DEFAULT 0,
  ADD COLUMN IF NOT EXISTS streak_freeze_30d_claimed boolean DEFAULT false,
  ADD COLUMN IF NOT EXISTS kudos_streak            int     DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_kudos_given_date   date    NULL;

-- ─── 2. streak_checkins table ──────────────────────────────
CREATE TABLE IF NOT EXISTS streak_checkins (
  developer_id  bigint    NOT NULL REFERENCES developers(id),
  checkin_date  date      NOT NULL DEFAULT current_date,
  type          text      NOT NULL DEFAULT 'active' CHECK (type IN ('active', 'frozen')),
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (developer_id, checkin_date)
);

CREATE INDEX IF NOT EXISTS idx_streak_checkins_dev_date
  ON streak_checkins (developer_id, checkin_date DESC);

ALTER TABLE streak_checkins ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "streak_checkins_public_read" ON streak_checkins;
CREATE POLICY "streak_checkins_public_read" ON streak_checkins
  FOR SELECT USING (true);

-- ─── 3. streak_freeze_log table ────────────────────────────
CREATE TABLE IF NOT EXISTS streak_freeze_log (
  id            uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  developer_id  bigint      NOT NULL REFERENCES developers(id),
  action        text        NOT NULL CHECK (action IN ('purchased', 'granted_milestone', 'consumed')),
  frozen_date   date        NULL,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_streak_freeze_log_dev
  ON streak_freeze_log (developer_id, created_at DESC);

ALTER TABLE streak_freeze_log ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "streak_freeze_log_public_read" ON streak_freeze_log;
CREATE POLICY "streak_freeze_log_public_read" ON streak_freeze_log
  FOR SELECT USING (true);

-- ─── 4. perform_checkin RPC ────────────────────────────────
CREATE OR REPLACE FUNCTION perform_checkin(p_developer_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
  v_last_date    date;
  v_streak       int;
  v_longest      int;
  v_freezes      int;
  v_today        date := current_date;
  v_was_frozen   boolean := false;
BEGIN
  -- Lock the developer row to prevent race conditions
  SELECT last_checkin_date, app_streak, app_longest_streak, streak_freezes_available
    INTO v_last_date, v_streak, v_longest, v_freezes
    FROM developers
   WHERE id = p_developer_id
     FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'checked_in', false,
      'error', 'developer_not_found'
    );
  END IF;

  -- Already checked in today: idempotent return
  IF v_last_date = v_today THEN
    RETURN jsonb_build_object(
      'checked_in', false,
      'already_today', true,
      'streak', v_streak,
      'longest', v_longest
    );
  END IF;

  -- Consecutive day: streak + 1
  IF v_last_date = v_today - 1 THEN
    v_streak := v_streak + 1;

  -- Missed exactly 1 day AND has freeze available
  ELSIF v_last_date = v_today - 2 AND v_freezes > 0 THEN
    v_freezes := v_freezes - 1;
    v_streak := v_streak + 1;
    v_was_frozen := true;

    -- Insert the frozen day check-in (yesterday)
    INSERT INTO streak_checkins (developer_id, checkin_date, type)
    VALUES (p_developer_id, v_today - 1, 'frozen')
    ON CONFLICT DO NOTHING;

    -- Log the freeze consumption
    INSERT INTO streak_freeze_log (developer_id, action, frozen_date)
    VALUES (p_developer_id, 'consumed', v_today - 1);

  -- Any other gap: reset
  ELSE
    v_streak := 1;
  END IF;

  -- Update longest
  IF v_streak > v_longest THEN
    v_longest := v_streak;
  END IF;

  -- Update developer row
  UPDATE developers
     SET app_streak = v_streak,
         app_longest_streak = v_longest,
         last_checkin_date = v_today,
         streak_freezes_available = v_freezes
   WHERE id = p_developer_id;

  -- Insert today's check-in
  INSERT INTO streak_checkins (developer_id, checkin_date, type)
  VALUES (p_developer_id, v_today, 'active')
  ON CONFLICT DO NOTHING;

  RETURN jsonb_build_object(
    'checked_in', true,
    'already_today', false,
    'streak', v_streak,
    'longest', v_longest,
    'was_frozen', v_was_frozen
  );
END;
$$;

-- ─── 5. grant_streak_freeze RPC ───────────────────────────
CREATE OR REPLACE FUNCTION grant_streak_freeze(p_developer_id bigint)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  UPDATE developers
     SET streak_freezes_available = LEAST(streak_freezes_available + 1, 2)
   WHERE id = p_developer_id;
END;
$$;

-- ─── 6. Streak achievements ───────────────────────────────
INSERT INTO achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order)
VALUES
  ('on_fire',         'streak',       'On Fire',        '7-day app streak',   7,   'bronze',  'exclusive_badge', NULL, 200),
  ('dedicated',       'streak',       'Dedicated',      '30-day app streak',  30,  'silver',  'exclusive_badge', NULL, 201),
  ('obsessed',        'streak',       'Obsessed',       '100-day app streak', 100, 'gold',    'exclusive_badge', NULL, 202),
  ('no_life',         'streak',       'No Life',        '365-day app streak', 365, 'diamond', 'exclusive_badge', NULL, 203),
  ('generous_streak', 'kudos_streak', 'Generous Streak','7-day kudos streak', 7,   'bronze',  'exclusive_badge', NULL, 210)
ON CONFLICT (id) DO NOTHING;

-- ─── 7. Streak Freeze consumable item ─────────────────────
INSERT INTO items (id, category, name, description, price_usd_cents, price_brl_cents, is_active)
VALUES ('streak_freeze', 'consumable', 'Streak Freeze', 'Protects 1 day of absence. Max 2 stored.', 99, 490, true)
ON CONFLICT (id) DO NOTHING;


-- ============================================================
-- 015: Raid System
-- Adds raid PvP system with attacks, defense scores, graffiti
-- tags, raid XP/titles, vehicles, boosters, and achievements.
-- ============================================================

-- 1. New columns on developers
ALTER TABLE developers
  ADD COLUMN IF NOT EXISTS raid_xp                      int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS current_week_contributions   int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS current_week_kudos_given     int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS current_week_kudos_received  int NOT NULL DEFAULT 0;

-- 2. raids table
CREATE TABLE IF NOT EXISTS raids (
  id                UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  attacker_id       BIGINT      NOT NULL REFERENCES developers(id),
  defender_id       BIGINT      NOT NULL REFERENCES developers(id),
  attack_score      INT         NOT NULL,
  defense_score     INT         NOT NULL,
  success           BOOLEAN     NOT NULL,
  attack_breakdown  JSONB       NOT NULL DEFAULT '{}',
  defense_breakdown JSONB       NOT NULL DEFAULT '{}',
  attacker_vehicle  TEXT        NOT NULL DEFAULT 'airplane',
  attacker_tag_style TEXT       NOT NULL DEFAULT 'default',
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),

  CONSTRAINT raids_no_self CHECK (attacker_id != defender_id)
);

CREATE INDEX IF NOT EXISTS idx_raids_attacker         ON raids (attacker_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_raids_defender         ON raids (defender_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_raids_pair_week        ON raids (attacker_id, defender_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_raids_success_created  ON raids (success, created_at DESC) WHERE success = true;

ALTER TABLE raids ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "raids_public_read" ON raids;
CREATE POLICY "raids_public_read" ON raids FOR SELECT USING (true);

-- 3. raid_tags table
CREATE TABLE IF NOT EXISTS raid_tags (
  id            UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  raid_id       UUID        NOT NULL REFERENCES raids(id) ON DELETE CASCADE,
  building_id   BIGINT      NOT NULL REFERENCES developers(id),
  attacker_id   BIGINT      NOT NULL REFERENCES developers(id),
  attacker_login TEXT       NOT NULL,
  tag_style     TEXT        NOT NULL DEFAULT 'default',
  active        BOOLEAN     NOT NULL DEFAULT true,
  expires_at    TIMESTAMPTZ NOT NULL,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Only 1 active tag per building
CREATE UNIQUE INDEX IF NOT EXISTS idx_raid_tags_building_active
  ON raid_tags (building_id)
  WHERE active = true;

CREATE INDEX IF NOT EXISTS idx_raid_tags_expires
  ON raid_tags (expires_at);

ALTER TABLE raid_tags ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "raid_tags_public_read" ON raid_tags;
CREATE POLICY "raid_tags_public_read" ON raid_tags FOR SELECT USING (true);

-- 4. Raid achievements
INSERT INTO achievements (id, category, name, description, threshold, tier, reward_type, sort_order)
VALUES
  ('pickpocket',   'raid', 'Pickpocket',   'Earn 100 Raid XP',   100,   'bronze',  'exclusive_badge', 170),
  ('burglar',      'raid', 'Burglar',      'Earn 500 Raid XP',   500,   'silver',  'exclusive_badge', 171),
  ('heist_master', 'raid', 'Heist Master', 'Earn 2000 Raid XP',  2000,  'gold',    'exclusive_badge', 172),
  ('kingpin',      'raid', 'Kingpin',      'Earn 10000 Raid XP', 10000, 'diamond', 'exclusive_badge', 173)
ON CONFLICT (id) DO NOTHING;

-- 5. Raid items (vehicles, tags, consumable boosters)
INSERT INTO items (id, category, name, description, price_usd_cents, price_brl_cents, is_active, zone, metadata)
VALUES
  -- Vehicles (cosmetic only)
  ('raid_helicopter',   'effect',      'Helicopter',    'Raid vehicle: helicopter',   299, 1490, true, NULL, '{"type":"raid_vehicle"}'),
  ('raid_drone',        'effect',      'Stealth Drone', 'Raid vehicle: drone',        199, 990,  true, NULL, '{"type":"raid_vehicle"}'),
  ('raid_rocket',       'effect',      'Rocket',        'Raid vehicle: rocket',       399, 1990, true, NULL, '{"type":"raid_vehicle"}'),
  -- Custom tags (cosmetic)
  ('tag_neon',          'effect',      'Neon Tag',      'Neon-colored raid graffiti',  149, 790,  true, NULL, '{"type":"raid_tag"}'),
  ('tag_fire',          'effect',      'Fire Tag',      'Fire-animated raid graffiti', 199, 990,  true, NULL, '{"type":"raid_tag"}'),
  ('tag_gold',          'effect',      'Gold Tag',      'Golden raid graffiti',        249, 1290, true, NULL, '{"type":"raid_tag"}'),
  -- Consumable attack boosters (1-use each)
  ('raid_boost_small',  'consumable',  'War Paint',     '+5 attack for 1 raid',        99, 490,  true, NULL, '{"type":"raid_boost","bonus":5}'),
  ('raid_boost_medium', 'consumable',  'Battle Armor',  '+10 attack for 1 raid',      179, 890,  true, NULL, '{"type":"raid_boost","bonus":10}'),
  ('raid_boost_large',  'consumable',  'EMP Device',    '+20 attack for 1 raid',      299, 1490, true, NULL, '{"type":"raid_boost","bonus":20}')
ON CONFLICT (id) DO NOTHING;

-- 6. Increment weekly kudos counters RPC (called from kudos route)
CREATE OR REPLACE FUNCTION increment_kudos_week(p_giver_id bigint, p_receiver_id bigint)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE developers SET current_week_kudos_given = current_week_kudos_given + 1
  WHERE id = p_giver_id;
  UPDATE developers SET current_week_kudos_received = current_week_kudos_received + 1
  WHERE id = p_receiver_id;
END;
$$;

-- 7. Weekly stats refresh RPC
CREATE OR REPLACE FUNCTION refresh_weekly_kudos()
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  week_start DATE := date_trunc('week', now())::date;
BEGIN
  -- Kudos given this week
  UPDATE developers d SET current_week_kudos_given = COALESCE(sub.cnt, 0)
  FROM (
    SELECT giver_id, COUNT(*) as cnt
    FROM developer_kudos
    WHERE given_date >= week_start
    GROUP BY giver_id
  ) sub
  WHERE d.id = sub.giver_id;

  -- Kudos received this week
  UPDATE developers d SET current_week_kudos_received = COALESCE(sub.cnt, 0)
  FROM (
    SELECT receiver_id, COUNT(*) as cnt
    FROM developer_kudos
    WHERE given_date >= week_start
    GROUP BY receiver_id
  ) sub
  WHERE d.id = sub.receiver_id;

  -- Reset devs with 0 this week
  UPDATE developers SET current_week_kudos_given = 0
  WHERE current_week_kudos_given > 0
  AND id NOT IN (
    SELECT giver_id FROM developer_kudos WHERE given_date >= week_start
  );
  UPDATE developers SET current_week_kudos_received = 0
  WHERE current_week_kudos_received > 0
  AND id NOT IN (
    SELECT receiver_id FROM developer_kudos WHERE given_date >= week_start
  );
END;
$$;


-- ============================================================
-- 016: White Rabbit System
-- Adds rabbit progress columns to developers,
-- white_rabbit achievement, and white_rabbit crown item.
-- ============================================================

-- 1. New columns on developers
ALTER TABLE developers
  ADD COLUMN IF NOT EXISTS rabbit_progress     int         DEFAULT 0,
  ADD COLUMN IF NOT EXISTS rabbit_started_at   timestamptz NULL,
  ADD COLUMN IF NOT EXISTS rabbit_completed    boolean     DEFAULT false,
  ADD COLUMN IF NOT EXISTS rabbit_completed_at timestamptz NULL;

-- 2. Item: white_rabbit crown (achievement-only, not purchasable)
--    Must be inserted before achievement due to foreign key on reward_item_id
INSERT INTO items (id, category, name, description, price_usd_cents, price_brl_cents, is_active)
VALUES (
  'white_rabbit',
  'crown',
  'White Rabbit',
  'A mysterious white rabbit perched on your rooftop',
  0,
  0,
  false  -- not shown in shop, achievement unlock only
) ON CONFLICT (id) DO NOTHING;

-- 3. Achievement: white_rabbit (secret diamond tier)
INSERT INTO achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order)
VALUES (
  'white_rabbit',
  'secret',
  'White Rabbit',
  'Followed the white rabbit through the city',
  1,
  'diamond',
  'unlock_item',
  'white_rabbit',
  300
) ON CONFLICT (id) DO NOTHING;


-- A11: Seasonal/limited items system
-- Adds scarcity columns to items table for FOMO mechanics

-- Temporal scarcity: item available until this date (NULL = always available)
alter table items add column if not exists available_until timestamptz default null;

-- Quantity scarcity: max copies that can be sold (NULL = unlimited)
alter table items add column if not exists max_quantity int default null;

-- Exclusive flag: item will never return after expiring (collector's item)
alter table items add column if not exists is_exclusive boolean default false;

-- Computed: current purchase count per item (for remaining calculation)
-- We already have the purchases table, so remaining = max_quantity - count(purchases where item_id = X)

-- Index for quick availability checks
create index if not exists idx_items_available_until on items (available_until) where available_until is not null;


-- A12: Streak rewards system
-- Tracks which streak milestone rewards have been claimed per developer

create table if not exists streak_rewards (
  id            uuid primary key default gen_random_uuid(),
  developer_id  bigint not null references developers(id),
  milestone     int not null,          -- streak day milestone (3, 7, 14, 30)
  item_id       text not null,         -- item granted
  claimed_at    timestamptz default now(),
  unique(developer_id, milestone)      -- each milestone claimed once
);

-- RLS: devs can read their own rewards
alter table streak_rewards enable row level security;

create policy "Users can read own streak rewards"
  on streak_rewards for select
  using (developer_id in (
    select id from developers where claimed_by = auth.uid()
  ));


-- 019_districts.sql
-- Sprint 1: Districts foundation

-- 1a. Districts reference table (10 rows seeded)
CREATE TABLE districts (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  description TEXT,
  color TEXT,
  population INT DEFAULT 0,
  total_contributions BIGINT DEFAULT 0,
  weekly_score BIGINT DEFAULT 0,
  mayor_id INT REFERENCES developers(id),
  created_at TIMESTAMPTZ DEFAULT now()
);

INSERT INTO districts (id, name, color) VALUES
  ('frontend',   'Frontend',       '#3b82f6'),
  ('backend',    'Backend',        '#ef4444'),
  ('fullstack',  'Full Stack',     '#a855f7'),
  ('mobile',     'Mobile',         '#22c55e'),
  ('data_ai',    'Data & AI',      '#06b6d4'),
  ('devops',     'DevOps & Cloud', '#f97316'),
  ('security',   'Security',       '#dc2626'),
  ('gamedev',    'GameDev',        '#ec4899'),
  ('vibe_coder', 'Vibe Coder',     '#8b5cf6'),
  ('creator',    'Creator',        '#eab308');

-- 1b. New columns on developers
ALTER TABLE developers ADD COLUMN district TEXT REFERENCES districts(id);
ALTER TABLE developers ADD COLUMN district_chosen BOOLEAN DEFAULT false;
ALTER TABLE developers ADD COLUMN district_changes_count INT DEFAULT 0;
ALTER TABLE developers ADD COLUMN district_changed_at TIMESTAMPTZ;
ALTER TABLE developers ADD COLUMN district_rank INT;
CREATE INDEX idx_developers_district ON developers(district);
CREATE INDEX idx_developers_district_rank ON developers(district, district_rank);

-- 1c. District changes history table
CREATE TABLE district_changes (
  id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  developer_id INT REFERENCES developers(id) NOT NULL,
  from_district TEXT REFERENCES districts(id),
  to_district TEXT REFERENCES districts(id) NOT NULL,
  reason TEXT DEFAULT 'inferred',
  created_at TIMESTAMPTZ DEFAULT now()
);

-- 1d. Auto-inference for all existing devs
UPDATE developers SET district = CASE
  WHEN primary_language IN ('TypeScript','JavaScript','CSS','HTML','SCSS','Vue','Svelte') THEN 'frontend'
  WHEN primary_language IN ('Java','Go','Rust','C#','PHP','Ruby','Elixir','C','C++','Assembly','Verilog','VHDL') THEN 'backend'
  WHEN primary_language IN ('Python','Jupyter Notebook','R','Julia') THEN 'data_ai'
  WHEN primary_language IN ('Swift','Kotlin','Dart','Objective-C') THEN 'mobile'
  WHEN primary_language IN ('HCL','Shell','Dockerfile','Nix') THEN 'devops'
  WHEN primary_language IN ('GDScript','Lua') THEN 'gamedev'
  ELSE 'fullstack'
END
WHERE district IS NULL;

-- 1e. Update district population cache
UPDATE districts d SET population = (
  SELECT COUNT(*) FROM developers dev WHERE dev.district = d.id
);


-- 020: Add country column to sky_ad_events + pg_cron cleanup + expiry_notified

-- Country column for geo tracking (from x-vercel-ip-country header)
ALTER TABLE sky_ad_events ADD COLUMN IF NOT EXISTS country TEXT;
CREATE INDEX IF NOT EXISTS idx_sky_ad_events_country ON sky_ad_events(country) WHERE country IS NOT NULL;

-- Expiry notification tracking for Resend emails
ALTER TABLE sky_ads ADD COLUMN IF NOT EXISTS expiry_notified TEXT;

-- Recreate materialized view (unchanged schema, just ensures it exists)
DROP MATERIALIZED VIEW IF EXISTS sky_ad_daily_stats;
CREATE MATERIALIZED VIEW sky_ad_daily_stats AS
SELECT
  ad_id,
  date_trunc('day', created_at)::date AS day,
  COUNT(*) FILTER (WHERE event_type = 'impression') AS impressions,
  COUNT(*) FILTER (WHERE event_type = 'click') AS clicks,
  COUNT(*) FILTER (WHERE event_type = 'cta_click') AS cta_clicks
FROM sky_ad_events
GROUP BY ad_id, date_trunc('day', created_at)::date;

CREATE UNIQUE INDEX idx_sky_ad_daily_stats ON sky_ad_daily_stats(ad_id, day);

-- pg_cron: refresh materialized view every 15 minutes
SELECT cron.schedule(
  'refresh-ad-stats',
  '*/15 * * * *',
  'REFRESH MATERIALIZED VIEW CONCURRENTLY sky_ad_daily_stats'
);

-- pg_cron: cleanup events older than 90 days (daily at 3am UTC)
SELECT cron.schedule(
  'cleanup-old-ad-events',
  '0 3 * * *',
  $$DELETE FROM sky_ad_events WHERE created_at < NOW() - INTERVAL '90 days'$$
);


-- Milestone celebrations: tracks when each milestone (10k, 15k, 20k...) was reached
CREATE TABLE IF NOT EXISTS milestone_celebrations (
  milestone   integer PRIMARY KEY,
  reached_at  timestamptz NOT NULL DEFAULT now()
);

-- 10K Pioneer achievement
INSERT INTO achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order)
VALUES (
  'pioneer_10k',
  'milestone',
  '10K Pioneer',
  'Was part of Git City when it reached 10,000 developers',
  0,
  'diamond',
  'exclusive_badge',
  NULL,
  0
) ON CONFLICT (id) DO NOTHING;

-- Bulk grant to ALL existing devs
INSERT INTO developer_achievements (developer_id, achievement_id)
SELECT id, 'pioneer_10k' FROM developers
ON CONFLICT (developer_id, achievement_id) DO NOTHING;


-- 022: Notification system (channel-agnostic: email, push, in_app)
-- Architecture based on Knock/Novu patterns. Email now, push ready.

-- ── developers table: email + activity tracking ──
ALTER TABLE developers
  ADD COLUMN IF NOT EXISTS email TEXT,
  ADD COLUMN IF NOT EXISTS email_verified BOOLEAN DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS email_updated_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS timezone TEXT DEFAULT 'UTC',
  ADD COLUMN IF NOT EXISTS last_active_at TIMESTAMPTZ;

CREATE INDEX IF NOT EXISTS idx_developers_email ON developers (email) WHERE email IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_developers_last_active_at ON developers (last_active_at) WHERE last_active_at IS NOT NULL;

-- ── notification_preferences ──
-- Per-category booleans apply to ALL channels.
-- Master toggles per channel (email_enabled, push_enabled).
-- channel_overrides JSONB for granular per-channel-per-category (Linear/Discord pattern).
-- digest_frequency lets users choose how often they get non-urgent notifications.
CREATE TABLE IF NOT EXISTS notification_preferences (
  developer_id     INTEGER PRIMARY KEY REFERENCES developers(id) ON DELETE CASCADE,
  -- Master channel toggles
  email_enabled    BOOLEAN NOT NULL DEFAULT TRUE,
  push_enabled     BOOLEAN NOT NULL DEFAULT TRUE,
  -- Per-category (applies to all channels unless overridden)
  transactional    BOOLEAN NOT NULL DEFAULT TRUE,
  social           BOOLEAN NOT NULL DEFAULT TRUE,
  digest           BOOLEAN NOT NULL DEFAULT TRUE,
  marketing        BOOLEAN NOT NULL DEFAULT FALSE,
  streak_reminders BOOLEAN NOT NULL DEFAULT TRUE,
  -- Digest frequency: how often batched notifications are flushed
  -- 'realtime' = send immediately, 'hourly' / 'daily' / 'weekly' = accumulate then flush
  digest_frequency TEXT NOT NULL DEFAULT 'realtime' CHECK (digest_frequency IN ('realtime', 'hourly', 'daily', 'weekly')),
  -- Push quiet hours (hour 0-23 in developer's timezone)
  quiet_hours_start SMALLINT,
  quiet_hours_end   SMALLINT,
  -- Granular per-channel-per-category overrides (Linear/Discord pattern)
  -- Example: {"email": {"social": false}, "push": {"digest": false}}
  channel_overrides JSONB DEFAULT '{}',
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE notification_preferences ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can read own preferences" ON notification_preferences
  FOR SELECT USING (
    developer_id IN (SELECT id FROM developers WHERE claimed_by = auth.uid())
  );

CREATE POLICY "Users can update own preferences" ON notification_preferences
  FOR UPDATE USING (
    developer_id IN (SELECT id FROM developers WHERE claimed_by = auth.uid())
  );

-- ── notification_log (channel-agnostic, with delivery lifecycle) ──
CREATE TABLE IF NOT EXISTS notification_log (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  developer_id      INTEGER NOT NULL REFERENCES developers(id) ON DELETE CASCADE,
  channel           TEXT NOT NULL CHECK (channel IN ('email', 'push', 'in_app')),
  notification_type TEXT NOT NULL,
  recipient         TEXT NOT NULL,       -- email address, push token, or dev ID
  title             TEXT NOT NULL,       -- email subject / push title
  provider_id       TEXT,                -- resend ID, FCM message ID, etc.
  status            TEXT NOT NULL DEFAULT 'sent',
  -- Delivery lifecycle (updated via provider webhooks)
  delivered_at      TIMESTAMPTZ,
  opened_at         TIMESTAMPTZ,
  clicked_at        TIMESTAMPTZ,
  failed_at         TIMESTAMPTZ,
  failure_reason    TEXT,
  metadata          JSONB DEFAULT '{}',
  dedup_key         TEXT,
  batch_id          INTEGER,             -- NULL if sent individually, FK if part of a batch
  created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  -- Dedup per channel: same raid alert can go via email AND push
  UNIQUE(dedup_key, channel)
);

CREATE INDEX IF NOT EXISTS idx_notification_log_dev_type ON notification_log (developer_id, notification_type);
CREATE INDEX IF NOT EXISTS idx_notification_log_dev_channel_created ON notification_log (developer_id, channel, created_at);
CREATE INDEX IF NOT EXISTS idx_notification_log_dedup ON notification_log (dedup_key, channel) WHERE dedup_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_notification_log_provider ON notification_log (provider_id) WHERE provider_id IS NOT NULL;

-- Server-only (no RLS policies = no access via anon key)
ALTER TABLE notification_log ENABLE ROW LEVEL SECURITY;

-- ── notification_batches (Knock digest pattern) ──
-- Accumulates events in a time window, cron flushes when closes_at passes.
-- Example: "raids:user_42" batch collects 5 raids over 1 hour, then sends 1 digest email.
CREATE TABLE IF NOT EXISTS notification_batches (
  id               SERIAL PRIMARY KEY,
  batch_key        TEXT NOT NULL,         -- deterministic: "raids:42", "social:42:daily"
  developer_id     INTEGER NOT NULL REFERENCES developers(id) ON DELETE CASCADE,
  notification_type TEXT NOT NULL,        -- category being batched
  channel          TEXT NOT NULL CHECK (channel IN ('email', 'push', 'in_app')),
  closes_at        TIMESTAMPTZ NOT NULL,  -- when this batch window ends
  processed_at     TIMESTAMPTZ,           -- NULL until flushed/sent
  created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE(batch_key, channel)              -- one open batch per key per channel
);

CREATE INDEX IF NOT EXISTS idx_batches_pending ON notification_batches (closes_at)
  WHERE processed_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_batches_dev ON notification_batches (developer_id)
  WHERE processed_at IS NULL;

ALTER TABLE notification_batches ENABLE ROW LEVEL SECURITY;

-- ── notification_batch_items ──
-- Individual events within a batch. Stored as JSONB for flexibility.
CREATE TABLE IF NOT EXISTS notification_batch_items (
  id         SERIAL PRIMARY KEY,
  batch_id   INTEGER NOT NULL REFERENCES notification_batches(id) ON DELETE CASCADE,
  event_data JSONB NOT NULL,             -- {raider: "xpto", success: true, ...}
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_batch_items_batch ON notification_batch_items (batch_id);

ALTER TABLE notification_batch_items ENABLE ROW LEVEL SECURITY;

-- ── notification_suppressions (channel-aware) ──
CREATE TABLE IF NOT EXISTS notification_suppressions (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  identifier TEXT NOT NULL,             -- email address or push token
  channel    TEXT NOT NULL CHECK (channel IN ('email', 'push')),
  reason     TEXT NOT NULL CHECK (reason IN ('bounce', 'complaint', 'manual_unsub', 'token_expired')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE(identifier, channel)
);

ALTER TABLE notification_suppressions ENABLE ROW LEVEL SECURITY;

-- ── push_subscriptions (ready for future use) ──
CREATE TABLE IF NOT EXISTS push_subscriptions (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  developer_id  INTEGER NOT NULL REFERENCES developers(id) ON DELETE CASCADE,
  token         TEXT NOT NULL UNIQUE,
  platform      TEXT NOT NULL CHECK (platform IN ('web', 'ios', 'android')),
  user_agent    TEXT,
  active        BOOLEAN NOT NULL DEFAULT TRUE,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_used_at  TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_push_subs_dev ON push_subscriptions (developer_id) WHERE active = TRUE;

ALTER TABLE push_subscriptions ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can manage own push subscriptions" ON push_subscriptions
  FOR ALL USING (
    developer_id IN (SELECT id FROM developers WHERE claimed_by = auth.uid())
  );

-- FK from notification_log.batch_id (deferred because tables created in order)
ALTER TABLE notification_log
  ADD CONSTRAINT fk_notification_log_batch
  FOREIGN KEY (batch_id) REFERENCES notification_batches(id) ON DELETE SET NULL;

-- ══════════════════════════════════════════════════════════════
-- MANUAL SQL (run separately in Supabase SQL editor):
--
-- Backfill emails from auth.users:
--   UPDATE developers d
--   SET email = u.email, email_updated_at = NOW()
--   FROM auth.users u
--   WHERE d.claimed_by = u.id AND d.email IS NULL AND u.email IS NOT NULL;
--
-- Insert default preferences for all claimed developers:
--   INSERT INTO notification_preferences (developer_id)
--   SELECT id FROM developers WHERE claimed = TRUE
--   ON CONFLICT (developer_id) DO NOTHING;
-- ══════════════════════════════════════════════════════════════


-- Add city_theme column to developers table
-- Stores the user's preferred theme index (0=Midnight, 1=Sunset, 2=Neon, 3=Emerald)
alter table developers add column if not exists city_theme smallint not null default 0;


-- Roadmap feature voting
create table roadmap_votes (
  id bigint generated always as identity primary key,
  developer_id bigint not null references developers(id) on delete cascade,
  item_id text not null,
  created_at timestamptz not null default now(),
  unique(developer_id, item_id)
);

create index idx_roadmap_votes_item on roadmap_votes(item_id);

alter table roadmap_votes enable row level security;

-- Public read for vote counts
create policy "Anyone can read votes"
  on roadmap_votes for select using (true);

-- INSERT/DELETE handled via service role (getSupabaseAdmin) in Server Actions
-- No anon-key write policies needed since auth is validated server-side


-- Sky collectibles: per-session fly scores with daily seed leaderboard
CREATE TABLE fly_scores (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  developer_id  int NOT NULL REFERENCES developers(id),
  score         int NOT NULL,
  collected     int NOT NULL,
  max_combo     int NOT NULL DEFAULT 1,
  flight_ms     int NOT NULL,
  seed          text NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX idx_fly_scores_seed_score ON fly_scores(seed, score DESC);
CREATE INDEX idx_fly_scores_developer  ON fly_scores(developer_id, created_at DESC);

ALTER TABLE fly_scores ENABLE ROW LEVEL SECURITY;
CREATE POLICY "fly_scores_read" ON fly_scores FOR SELECT USING (true);
CREATE POLICY "fly_scores_insert" ON fly_scores FOR INSERT WITH CHECK (false);


-- 026_dailies.sql — Daily missions system
-- 3 daily missions per player, deterministic via seed, with progress tracking

-- ─── Daily mission progress table ───────────────────────────────────────
CREATE TABLE IF NOT EXISTS daily_mission_progress (
  developer_id  bigint  NOT NULL REFERENCES developers(id),
  mission_date  date    NOT NULL DEFAULT current_date,
  mission_id    text    NOT NULL,
  progress      int     NOT NULL DEFAULT 0,
  completed     boolean NOT NULL DEFAULT false,
  completed_at  timestamptz,
  PRIMARY KEY (developer_id, mission_date, mission_id)
);

CREATE INDEX IF NOT EXISTS idx_dmp_dev_date
  ON daily_mission_progress(developer_id, mission_date DESC);

ALTER TABLE daily_mission_progress ENABLE ROW LEVEL SECURITY;

CREATE POLICY "dmp_public_read"
  ON daily_mission_progress FOR SELECT USING (true);

CREATE POLICY "dmp_service_insert"
  ON daily_mission_progress FOR INSERT WITH CHECK (false);

CREATE POLICY "dmp_service_update"
  ON daily_mission_progress FOR UPDATE USING (false);

-- ─── Columns on developers ─────────────────────────────────────────────
ALTER TABLE developers
  ADD COLUMN IF NOT EXISTS dailies_completed int DEFAULT 0,
  ADD COLUMN IF NOT EXISTS dailies_streak    int DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_dailies_date date;

-- ─── RPC: record mission progress (idempotent, race-safe) ──────────────
CREATE OR REPLACE FUNCTION record_mission_progress(
  p_developer_id bigint,
  p_mission_id   text,
  p_threshold    int,
  p_increment    int DEFAULT 1
)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_today    date := current_date;
  v_progress int;
  v_completed boolean;
BEGIN
  -- Upsert progress row
  INSERT INTO daily_mission_progress (developer_id, mission_date, mission_id, progress)
  VALUES (p_developer_id, v_today, p_mission_id, p_increment)
  ON CONFLICT (developer_id, mission_date, mission_id)
  DO UPDATE SET progress = LEAST(daily_mission_progress.progress + p_increment, p_threshold)
  WHERE daily_mission_progress.completed = false;

  -- Read current state
  SELECT progress, completed INTO v_progress, v_completed
  FROM daily_mission_progress
  WHERE developer_id = p_developer_id
    AND mission_date = v_today
    AND mission_id = p_mission_id;

  -- Auto-complete if threshold reached
  IF v_progress >= p_threshold AND NOT v_completed THEN
    UPDATE daily_mission_progress
    SET completed = true, completed_at = now()
    WHERE developer_id = p_developer_id
      AND mission_date = v_today
      AND mission_id = p_mission_id;

    v_completed := true;
  END IF;

  RETURN jsonb_build_object(
    'progress', v_progress,
    'completed', v_completed,
    'threshold', p_threshold
  );
END;
$$;

-- ─── RPC: complete all dailies (called when 3/3 done) ──────────────────
CREATE OR REPLACE FUNCTION complete_all_dailies(p_developer_id bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_today       date := current_date;
  v_last_date   date;
  v_old_streak  int;
  v_new_streak  int;
  v_total       int;
BEGIN
  -- Lock the developer row
  SELECT last_dailies_date, dailies_streak, dailies_completed
  INTO v_last_date, v_old_streak, v_total
  FROM developers
  WHERE id = p_developer_id
  FOR UPDATE;

  -- Already completed today
  IF v_last_date = v_today THEN
    RETURN jsonb_build_object('already_completed', true, 'streak', v_old_streak, 'total', v_total);
  END IF;

  -- Calculate streak
  IF v_last_date = v_today - 1 THEN
    v_new_streak := v_old_streak + 1;
  ELSE
    v_new_streak := 1;
  END IF;

  v_total := v_total + 1;

  UPDATE developers
  SET dailies_completed = v_total,
      dailies_streak = v_new_streak,
      last_dailies_date = v_today
  WHERE id = p_developer_id;

  RETURN jsonb_build_object(
    'already_completed', false,
    'streak', v_new_streak,
    'total', v_total
  );
END;
$$;

-- ─── Achievements (4 tiers) ────────────────────────────────────────────
INSERT INTO achievements (id, category, name, description, threshold, tier, reward_type, reward_item_id, sort_order)
VALUES
  ('daily_rookie',  'dailies', 'Daily Rookie',  'Complete all dailies 7 times',   7,   'bronze',  'exclusive_badge', NULL, 300),
  ('daily_regular', 'dailies', 'Daily Regular', 'Complete all dailies 30 times',  30,  'silver',  'exclusive_badge', NULL, 301),
  ('daily_master',  'dailies', 'Daily Master',  'Complete all dailies 100 times', 100, 'gold',    'exclusive_badge', NULL, 302),
  ('daily_legend',  'dailies', 'Daily Legend',  'Complete all dailies 365 times', 365, 'diamond', 'exclusive_badge', NULL, 303)
ON CONFLICT (id) DO NOTHING;


-- GitHub Star exclusive item (crown zone, free, unlocked by starring the repo)
INSERT INTO items (id, category, name, description, price_usd_cents, price_brl_cents, is_exclusive, is_active, zone)
VALUES ('github_star', 'crown', 'GitHub Star', 'Star the repo to unlock this exclusive crown item.', 0, 0, true, true, 'crown')
ON CONFLICT (id) DO NOTHING;


-- Optimize recalculate_ranks() to only update rows where rank actually changed.
-- Previously it updated ALL ~33k rows every 30 minutes, causing massive lock contention,
-- dead tuple bloat, and 10-120s latencies on unrelated queries.

-- Index to speed up the ranking window function
CREATE INDEX IF NOT EXISTS idx_developers_rank_order
  ON developers (contributions_total DESC, contributions DESC, github_login ASC);

CREATE OR REPLACE FUNCTION recalculate_ranks()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET statement_timeout = '120s'
AS $$
BEGIN
  WITH ranked AS (
    SELECT id, row_number() OVER (
      ORDER BY CASE WHEN contributions_total > 0 THEN contributions_total ELSE contributions END DESC,
      github_login ASC
    ) AS new_rank
    FROM developers
  )
  UPDATE developers d
  SET rank = r.new_rank
  FROM ranked r
  WHERE d.id = r.id
    AND d.rank IS DISTINCT FROM r.new_rank;

  UPDATE city_stats
  SET total_developers    = (SELECT count(*) FROM developers),
      total_contributions = (SELECT coalesce(sum(contributions), 0) FROM developers),
      updated_at          = now()
  WHERE id = 1;
END;
$$;

-- Lightweight function for new devs: assign last rank without full recalc
CREATE OR REPLACE FUNCTION assign_new_dev_rank(dev_id bigint)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER AS $$
BEGIN
  UPDATE developers SET rank = (SELECT count(*) FROM developers) WHERE id = dev_id AND rank IS NULL;
  UPDATE city_stats
  SET total_developers    = (SELECT count(*) FROM developers),
      total_contributions = (SELECT coalesce(sum(contributions), 0) FROM developers),
      updated_at          = now()
  WHERE id = 1;
END;
$$;

-- Reduce cron frequency from every 30 min to every 4 hours
SELECT cron.unschedule('recalculate-ranks');
SELECT cron.schedule('recalculate-ranks', '0 */4 * * *', 'SELECT recalculate_ranks()');


-- Single RPC that returns all city data in one SQL call.
-- Eliminates 30+ HTTP round-trips to PostgREST.
CREATE OR REPLACE FUNCTION get_city_snapshot()
RETURNS json
LANGUAGE sql
STABLE
SET statement_timeout = '60s'
AS $$
  SELECT json_build_object(
    'developers', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT id, github_login, name, avatar_url, contributions, total_stars,
               public_repos, primary_language, rank, claimed,
               COALESCE(kudos_count, 0) AS kudos_count,
               COALESCE(visit_count, 0) AS visit_count,
               contributions_total, contribution_years, total_prs, total_reviews,
               repos_contributed_to, followers, following, organizations_count,
               account_created_at, current_streak, active_days_last_year,
               language_diversity,
               COALESCE(app_streak, 0) AS app_streak,
               COALESCE(rabbit_completed, false) AS rabbit_completed,
               district, district_chosen,
               COALESCE(raid_xp, 0) AS raid_xp,
               COALESCE(current_week_contributions, 0) AS current_week_contributions,
               COALESCE(current_week_kudos_given, 0) AS current_week_kudos_given,
               COALESCE(current_week_kudos_received, 0) AS current_week_kudos_received
        FROM developers
        ORDER BY rank ASC
      ) t
    ),
    'purchases', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT developer_id, item_id
        FROM purchases
        WHERE status = 'completed' AND gifted_to IS NULL
      ) t
    ),
    'gift_purchases', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT gifted_to, item_id
        FROM purchases
        WHERE status = 'completed' AND gifted_to IS NOT NULL
      ) t
    ),
    'customizations', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT developer_id, item_id, config
        FROM developer_customizations
        WHERE item_id IN ('custom_color', 'billboard', 'loadout')
      ) t
    ),
    'achievements', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT developer_id, achievement_id
        FROM developer_achievements
      ) t
    ),
    'raid_tags', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT building_id, attacker_login, tag_style, expires_at
        FROM raid_tags
        WHERE active = true
      ) t
    ),
    'stats', (
      SELECT row_to_json(t)
      FROM (SELECT * FROM city_stats WHERE id = 1) t
    )
  );
$$;


-- Cache table for pre-computed city snapshot.
-- Eliminates 114s CPU-bound query from user request path.
CREATE TABLE IF NOT EXISTS city_snapshot_cache (
  id   int PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  data jsonb NOT NULL,
  refreshed_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE city_snapshot_cache ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Anyone can read snapshot cache"
  ON city_snapshot_cache FOR SELECT
  USING (true);

-- Background function that refreshes the cache.
-- Called by pg_cron every 5 minutes.
CREATE OR REPLACE FUNCTION refresh_city_snapshot()
RETURNS void
LANGUAGE plpgsql
SET statement_timeout = '180s'
AS $$
DECLARE
  snapshot json;
BEGIN
  SELECT get_city_snapshot() INTO snapshot;

  INSERT INTO city_snapshot_cache (id, data, refreshed_at)
  VALUES (1, snapshot::jsonb, now())
  ON CONFLICT (id) DO UPDATE
    SET data = EXCLUDED.data,
        refreshed_at = EXCLUDED.refreshed_at;
END;
$$;

-- Thin RPC for the API to call.
CREATE OR REPLACE FUNCTION get_cached_city_snapshot()
RETURNS jsonb
LANGUAGE sql
STABLE
SET statement_timeout = '5s'
AS $$
  SELECT data FROM city_snapshot_cache WHERE id = 1;
$$;

-- Bump the statement_timeout on the original RPC so the background
-- refresh doesn't get killed mid-query.
CREATE OR REPLACE FUNCTION get_city_snapshot()
RETURNS json
LANGUAGE sql
STABLE
SET statement_timeout = '180s'
AS $$
  SELECT json_build_object(
    'developers', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT id, github_login, name, avatar_url, contributions, total_stars,
               public_repos, primary_language, rank, claimed,
               COALESCE(kudos_count, 0) AS kudos_count,
               COALESCE(visit_count, 0) AS visit_count,
               contributions_total, contribution_years, total_prs, total_reviews,
               repos_contributed_to, followers, following, organizations_count,
               account_created_at, current_streak, active_days_last_year,
               language_diversity,
               COALESCE(app_streak, 0) AS app_streak,
               COALESCE(rabbit_completed, false) AS rabbit_completed,
               district, district_chosen,
               COALESCE(raid_xp, 0) AS raid_xp,
               COALESCE(current_week_contributions, 0) AS current_week_contributions,
               COALESCE(current_week_kudos_given, 0) AS current_week_kudos_given,
               COALESCE(current_week_kudos_received, 0) AS current_week_kudos_received
        FROM developers
        ORDER BY rank ASC
      ) t
    ),
    'purchases', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT developer_id, item_id
        FROM purchases
        WHERE status = 'completed' AND gifted_to IS NULL
      ) t
    ),
    'gift_purchases', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT gifted_to, item_id
        FROM purchases
        WHERE status = 'completed' AND gifted_to IS NOT NULL
      ) t
    ),
    'customizations', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT developer_id, item_id, config
        FROM developer_customizations
        WHERE item_id IN ('custom_color', 'billboard', 'loadout')
      ) t
    ),
    'achievements', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT developer_id, achievement_id
        FROM developer_achievements
      ) t
    ),
    'raid_tags', (
      SELECT COALESCE(json_agg(row_to_json(t)), '[]'::json)
      FROM (
        SELECT building_id, attacker_login, tag_style, expires_at
        FROM raid_tags
        WHERE active = true
      ) t
    ),
    'stats', (
      SELECT row_to_json(t)
      FROM (SELECT * FROM city_stats WHERE id = 1) t
    )
  );
$$;

-- Schedule refresh every 5 minutes via pg_cron.
DO $$
BEGIN
  PERFORM cron.unschedule('refresh-city-snapshot');
EXCEPTION WHEN OTHERS THEN
  -- Job doesn't exist yet, ignore
END;
$$;

SELECT cron.schedule(
  'refresh-city-snapshot',
  '*/5 * * * *',
  $$SELECT refresh_city_snapshot()$$
);

