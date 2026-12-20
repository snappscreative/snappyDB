-- SnappyDB for Supabase: run once in the SQL editor or as a migration; running it again is safe.
-- One table for every synced type, keyed by user, collection (the storageName) and the object's id as JSON.
-- Row Level Security keeps each signed-in user to their own rows. Queries compare values the way the device does:
-- missing, null, objects and arrays as null, then numbers and Booleans (as 1 and 0), then text by its UTF-8 bytes.

-- Objects

create table if not exists public.snappy_objects (
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  collection text not null,
  id text not null,
  payload jsonb,
  version integer not null default 1,
  deleted boolean not null default false,
  updated_at timestamptz not null default clock_timestamp(),
  xid xid8 not null default pg_current_xact_id(),
  row_key bigint generated always as identity,
  primary key (user_id, collection, id)
);

-- Tables from an earlier schema get the transaction id too
alter table public.snappy_objects add column if not exists xid xid8 not null default pg_current_xact_id();
drop index if exists public.snappy_objects_pull;
create index if not exists snappy_objects_pull on public.snappy_objects (user_id, collection, xid, row_key);

-- Every write moves the row to the end of the pull order, by its transaction id.
-- A write from an older app version never replaces a newer row: it's refused, the row stays as it is, and the old app gets newerVersion
create or replace function public.snappy_touch() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'UPDATE' and new.version < old.version then
    raise exception 'snappy_newer_version' using detail = old.version::text;
  end if;
  new.updated_at := clock_timestamp();
  new.xid := pg_current_xact_id();
  return new;
end $$;

drop trigger if exists snappy_objects_touch on public.snappy_objects;
create trigger snappy_objects_touch before insert or update on public.snappy_objects
for each row execute function public.snappy_touch();

alter table public.snappy_objects enable row level security;

drop policy if exists snappy_objects_own on public.snappy_objects;
create policy snappy_objects_own on public.snappy_objects for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- Supabase grants everything on new tables by default; no delete, so other devices learn of deletes from the markers
revoke all on public.snappy_objects from public, anon, authenticated;
grant select, insert, update on public.snappy_objects to authenticated;

-- Comparing values

do $$ begin
  create type public.snappy_value as (rank integer, num numeric, txt bytea);
exception when duplicate_object then null;
end $$;

-- Rank 0 null, 1 number, 2 text, so a row comparison orders them like SQLite
create or replace function public.snappy_value(v jsonb) returns public.snappy_value
language sql immutable set search_path = '' as $$
  select case jsonb_typeof(v)
    when 'number' then row(1, v::numeric, ''::bytea)::public.snappy_value
    when 'boolean' then row(1, case when v = 'true'::jsonb then 1 else 0 end, ''::bytea)::public.snappy_value
    when 'string' then row(2, 0, convert_to(v #>> '{}', 'UTF8'))::public.snappy_value
    else row(0, 0, ''::bytea)::public.snappy_value
  end
$$;

-- Every condition has to match: [{"path": ["owner", "name"], "op": "eq", "value": "Ann"}, ...]
create or replace function public.snappy_matches(p_payload jsonb, p_conditions jsonb) returns boolean
language plpgsql immutable set search_path = '' as $$
declare
  c jsonb;
  f public.snappy_value;
  v public.snappy_value;
  op text;
begin
  for c in select value from jsonb_array_elements(coalesce(p_conditions, '[]'::jsonb)) loop
    f := public.snappy_value(p_payload #> array(select key from jsonb_array_elements_text(c -> 'path') with ordinality as k(key, ord) order by ord));
    v := public.snappy_value(c -> 'value');
    op := c ->> 'op';
    if v.rank = 0 then
      if op = 'eq' and f.rank = 0 then continue; end if;
      if op = 'ne' and f.rank <> 0 then continue; end if;
      return false;
    end if;
    if f.rank = 0 then return false; end if;
    if op = 'eq' and f = v then continue; end if;
    if op = 'ne' and f <> v then continue; end if;
    if op = 'lt' and f < v then continue; end if;
    if op = 'le' and f <= v then continue; end if;
    if op = 'gt' and f > v then continue; end if;
    if op = 'ge' and f >= v then continue; end if;
    if op = 'contains' and f.rank = 2 and v.rank = 2 and position(v.txt in f.txt) > 0 then continue; end if;
    return false;
  end loop;
  return true;
end $$;

-- Queries

-- Ties, and everything without a sort, go by the id's value, then its bytes
create or replace function public.snappy_query(
  p_collection text,
  p_conditions jsonb default '[]',
  p_sorts jsonb default '[]',
  p_limit integer default null,
  p_offset integer default 0
) returns setof public.snappy_objects
language plpgsql stable security invoker set search_path = '' as $$
declare
  s jsonb;
  ordering text := '';
begin
  for s in select value from jsonb_array_elements(coalesce(p_sorts, '[]'::jsonb)) loop
    ordering := ordering || format('public.snappy_value(payload #> %L::text[]) %s, ',
      (select coalesce(array_agg(key order by ord), '{}') from jsonb_array_elements_text(s -> 'path') with ordinality as k(key, ord))::text,
      case when (s ->> 'desc')::boolean then 'desc' else 'asc' end);
  end loop;
  return query execute format(
    'select * from public.snappy_objects
     where user_id = (select auth.uid()) and collection = $1 and not deleted and public.snappy_matches(payload, $2)
     order by %s (case when jsonb_typeof(id::jsonb) in (''object'', ''array'')
                       then row(2, 0, convert_to(id, ''UTF8''))::public.snappy_value
                       else public.snappy_value(id::jsonb) end),
              convert_to(id, %L)
     limit $3 offset $4', ordering, 'UTF8')
    using p_collection, p_conditions, p_limit, coalesce(p_offset, 0);
end $$;

create or replace function public.snappy_count(p_collection text, p_conditions jsonb default '[]') returns bigint
language sql stable security invoker set search_path = '' as $$
  select count(*) from public.snappy_objects
  where user_id = (select auth.uid()) and collection = p_collection and not deleted and public.snappy_matches(payload, p_conditions)
$$;

-- Changes after a position, deletes included, in transaction order. Only rows from transactions older than every one still running are returned,
-- so a transaction that commits late is never skipped: its rows come in a later pull
-- The cost: a transaction left open anywhere on the database holds every pull back until it ends; idle_in_transaction_session_timeout limits that
drop function if exists public.snappy_pull(text, timestamptz, bigint, integer, integer);
create or replace function public.snappy_pull(
  p_collection text,
  p_after_xid xid8 default null,
  p_after_key bigint default 0,
  p_limit integer default 500
) returns setof public.snappy_objects
language sql stable security invoker set search_path = '' as $$
  select * from public.snappy_objects
  where user_id = (select auth.uid()) and collection = p_collection
    and xid < pg_snapshot_xmin(pg_current_snapshot())
    and (xid, row_key) > (coalesce(p_after_xid, '0'::xid8), coalesce(p_after_key, 0))
  order by xid, row_key
  limit p_limit
$$;

revoke all on function public.snappy_query(text, jsonb, jsonb, integer, integer) from public, anon;
revoke all on function public.snappy_count(text, jsonb) from public, anon;
revoke all on function public.snappy_pull(text, xid8, bigint, integer) from public, anon;
grant execute on function public.snappy_query(text, jsonb, jsonb, integer, integer) to authenticated;
grant execute on function public.snappy_count(text, jsonb) to authenticated;
grant execute on function public.snappy_pull(text, xid8, bigint, integer) to authenticated;

-- Events from SupabaseReporter, optional: insert only, nobody reads them through the API; view them in the dashboard.
-- Anyone with the publishable key can insert, with no rate limit; leave this part out without the reporter

create table if not exists public.snappy_events (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  app text check (length(app) <= 200),
  app_version text check (length(app_version) <= 50),
  os text check (length(os) <= 200),
  name text not null check (length(name) <= 100),
  collection text check (length(collection) <= 200),
  details jsonb not null default '{}' check (pg_column_size(details) <= 4096)
);

alter table public.snappy_events enable row level security;

drop policy if exists snappy_events_insert on public.snappy_events;
create policy snappy_events_insert on public.snappy_events for insert to anon, authenticated with check (true);

revoke all on public.snappy_events from public, anon, authenticated;
-- SupabaseReporter sends with the publishable key and no user token, so anon needs insert; without the reporter, revoke it:
--   revoke insert on public.snappy_events from anon;
grant insert on public.snappy_events to anon, authenticated;
