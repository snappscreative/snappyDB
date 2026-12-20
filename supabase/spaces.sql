-- SnappyDB spaces for Supabase, optional: one shared data set per league, club or team, with members and roles.
-- Run after schema.sql, once in the SQL editor or as a migration; running it again is safe. The personal tables and functions stay as they are.
-- Every client (Swift, Kotlin, a web portal) uses the same functions, so this file is the contract between them.
--
-- Reads go through Row Level Security. Every write goes through a function: no client may insert, update or delete a row itself.
-- A function that refuses raises one of these messages, with the reason's value as the detail:
--   snappy_not_member      not in the space, or removed: forget its cache and its queue
--   snappy_pending         waiting for an admin
--   snappy_not_allowed     the role doesn't allow it
--   snappy_access_changed  what the caller may read changed: pull again from the start (detail: the new access)
--   snappy_no_rule         the collection has no row in snappy_space_rules (detail: the collection)
--   snappy_wrong_code, snappy_name_required, snappy_last_admin, snappy_bad_code, snappy_code_taken, snappy_newer_version, snappy_bad_id, snappy_refused

-- Tables

create table if not exists public.snappy_spaces (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(name) between 1 and 200),
  created_at timestamptz not null default now()
);

-- Apart from the space, because pending members can read that. No row means nobody can join
create table if not exists public.snappy_space_codes (
  space_id uuid primary key references public.snappy_spaces (id) on delete cascade,
  code text not null
);
create unique index if not exists snappy_space_codes_code on public.snappy_space_codes (lower(code));

-- details holds what only the member and the admins may see, such as a mobile number
create table if not exists public.snappy_space_members (
  space_id uuid not null references public.snappy_spaces (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  role text not null default 'member' check (role in ('admin', 'member')),
  status text not null default 'pending' check (status in ('pending', 'approved')),
  name text not null check (length(name) between 1 and 100),
  details jsonb not null default '{}' check (jsonb_typeof(details) = 'object' and pg_column_size(details) <= 4096),
  joined_at timestamptz not null default now(),
  primary key (space_id, user_id)
);
create index if not exists snappy_space_members_user on public.snappy_space_members (user_id);

-- Who reads and writes each collection, set up with the space. A collection without a row is closed to everyone, so a misspelled name never leaks.
--   read:  member = every approved member, owner = the row's owner and the admins, admin = the admins
--   write: member = every approved member, owner = one row per member and parent (an RSVP, a rating), admin = the admins
create table if not exists public.snappy_space_rules (
  space_id uuid not null references public.snappy_spaces (id) on delete cascade,
  collection text not null,
  read_rule text not null check (read_rule in ('member', 'owner', 'admin')),
  write_rule text not null check (write_rule in ('member', 'owner', 'admin')),
  primary key (space_id, collection)
);

-- The columns of snappy_objects, keyed by space instead of user. The owner is who the row is about in an owner collection, otherwise who created it
create table if not exists public.snappy_space_objects (
  space_id uuid not null references public.snappy_spaces (id) on delete cascade,
  collection text not null,
  id text not null,
  owner_id uuid references auth.users (id) on delete set null,
  payload jsonb,
  version integer not null default 1,
  deleted boolean not null default false,
  updated_at timestamptz not null default clock_timestamp(),
  xid xid8 not null default pg_current_xact_id(),
  row_key bigint generated always as identity,
  primary key (space_id, collection, id)
);
create index if not exists snappy_space_objects_pull on public.snappy_space_objects (space_id, collection, xid, row_key);
create index if not exists snappy_space_objects_owner on public.snappy_space_objects (owner_id);

drop trigger if exists snappy_space_objects_touch on public.snappy_space_objects;
create trigger snappy_space_objects_touch before insert or update on public.snappy_space_objects
for each row execute function public.snappy_touch();

-- Access

-- The caller's spaces as an approved member. Definer, so the policies below never read a table through its own policy
create or replace function public.snappy_space_roles() returns table (space_id uuid, role text)
language sql stable security definer set search_path = '' as $$
  select m.space_id, m.role from public.snappy_space_members m
  where m.user_id = (select auth.uid()) and m.status = 'approved'
$$;

-- The collections the caller can read, and whether that's every row or only their own
create or replace function public.snappy_space_reads() returns table (space_id uuid, collection text, every_row boolean)
language sql stable security definer set search_path = '' as $$
  select r.space_id, r.collection, m.role = 'admin' or r.read_rule = 'member'
  from public.snappy_space_members m join public.snappy_space_rules r on r.space_id = m.space_id
  where m.user_id = (select auth.uid()) and m.status = 'approved' and (m.role = 'admin' or r.read_rule <> 'admin')
$$;

alter table public.snappy_spaces enable row level security;
alter table public.snappy_space_codes enable row level security;
alter table public.snappy_space_members enable row level security;
alter table public.snappy_space_rules enable row level security;
alter table public.snappy_space_objects enable row level security;

-- A pending member sees the space's name and their own row, nothing else
drop policy if exists snappy_spaces_read on public.snappy_spaces;
create policy snappy_spaces_read on public.snappy_spaces for select to authenticated
  using (id in (select m.space_id from public.snappy_space_members m where m.user_id = (select auth.uid())));

drop policy if exists snappy_space_codes_read on public.snappy_space_codes;
create policy snappy_space_codes_read on public.snappy_space_codes for select to authenticated
  using (space_id in (select r.space_id from public.snappy_space_roles() r where r.role = 'admin'));

drop policy if exists snappy_space_members_read on public.snappy_space_members;
create policy snappy_space_members_read on public.snappy_space_members for select to authenticated
  using (user_id = (select auth.uid()) or space_id in (select r.space_id from public.snappy_space_roles() r where r.role = 'admin'));

drop policy if exists snappy_space_rules_read on public.snappy_space_rules;
create policy snappy_space_rules_read on public.snappy_space_rules for select to authenticated
  using (space_id in (select r.space_id from public.snappy_space_roles() r where r.role = 'admin'));

drop policy if exists snappy_space_objects_read on public.snappy_space_objects;
create policy snappy_space_objects_read on public.snappy_space_objects for select to authenticated
  using ((space_id, collection) in (select r.space_id, r.collection from public.snappy_space_reads() r where r.every_row)
    or (owner_id = (select auth.uid()) and (space_id, collection) in (select r.space_id, r.collection from public.snappy_space_reads() r)));

revoke all on public.snappy_spaces, public.snappy_space_codes, public.snappy_space_members, public.snappy_space_rules, public.snappy_space_objects from public, anon, authenticated;
grant select on public.snappy_spaces, public.snappy_space_codes, public.snappy_space_members, public.snappy_space_rules, public.snappy_space_objects to authenticated;

-- Raises unless the caller is an approved member, and returns their role. Row Level Security alone would answer with no rows,
-- which looks like "nothing changed" to a phone that still has the old ones
create or replace function public.snappy_space_role(p_space uuid) returns text
language plpgsql stable security definer set search_path = '' as $$
declare
  m public.snappy_space_members;
begin
  select * into m from public.snappy_space_members s where s.space_id = p_space and s.user_id = (select auth.uid());
  if not found then raise exception 'snappy_not_member'; end if;
  if m.status <> 'approved' then raise exception 'snappy_pending'; end if;
  return m.role;
end $$;

-- What the caller may read in a collection, as text a phone keeps beside its pull position: the same text means the position is still good
create or replace function public.snappy_space_access(p_space uuid, p_collection text) returns text
language plpgsql stable security definer set search_path = '' as $$
declare
  v_role text := public.snappy_space_role(p_space);
  v_read text;
begin
  select r.read_rule into v_read from public.snappy_space_rules r where r.space_id = p_space and r.collection = p_collection;
  if not found then raise exception 'snappy_no_rule' using detail = p_collection; end if;
  if v_role = 'admin' or v_read = 'member' then return 'all'; end if;
  if v_read = 'owner' then return 'own'; end if;
  raise exception 'snappy_not_allowed' using detail = p_collection;
end $$;

-- Membership

-- Joins with the space's code and waits for an admin. Someone already in the space only updates their name and details (null keeps them): role and status stay.
-- Codes compare trimmed, in any case. There is no limit on attempts: a guessed code gives a pending row, which reads nothing
create or replace function public.snappy_space_join(p_code text, p_name text, p_details jsonb default null)
returns table (space_id uuid, space_name text, role text, status text)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
declare
  v_space uuid;
begin
  if auth.uid() is null then raise exception 'snappy_not_allowed'; end if;
  select c.space_id into v_space from public.snappy_space_codes c where lower(c.code) = lower(btrim(p_code, E' \t\r\n'));
  if not found then raise exception 'snappy_wrong_code'; end if;
  if coalesce(btrim(p_name, E' \t\r\n'), '') = '' then raise exception 'snappy_name_required'; end if;
  insert into public.snappy_space_members as m (space_id, user_id, name, details)
    values (v_space, auth.uid(), btrim(p_name, E' \t\r\n'), coalesce(p_details, '{}'))
    on conflict (space_id, user_id) do update set name = excluded.name, details = coalesce(p_details, m.details);
  return query select s.id, s.name, m.role, m.status
    from public.snappy_spaces s join public.snappy_space_members m on m.space_id = s.id
    where s.id = v_space and m.user_id = auth.uid();
end $$;

-- The caller's spaces, pending ones included: what an app asks at launch
create or replace function public.snappy_space_mine()
returns table (space_id uuid, space_name text, role text, status text, name text, details jsonb)
language sql stable security invoker set search_path = '' as $$
  select s.id, s.name, m.role, m.status, m.name, m.details
  from public.snappy_space_members m join public.snappy_spaces s on s.id = m.space_id
  where m.user_id = (select auth.uid()) order by m.joined_at, s.id
$$;

-- Everyone in the space with their details, for an admin
create or replace function public.snappy_space_people(p_space uuid)
returns table (user_id uuid, role text, status text, name text, details jsonb, joined_at timestamptz)
language plpgsql stable security invoker set search_path = '' as $$
begin
  if public.snappy_space_role(p_space) <> 'admin' then raise exception 'snappy_not_allowed'; end if;
  return query select m.user_id, m.role, m.status, m.name, m.details, m.joined_at
    from public.snappy_space_members m where m.space_id = p_space order by m.joined_at, m.user_id;
end $$;

-- The join code, for an admin; null when nobody can join
create or replace function public.snappy_space_code(p_space uuid) returns text
language plpgsql stable security invoker set search_path = '' as $$
begin
  if public.snappy_space_role(p_space) <> 'admin' then raise exception 'snappy_not_allowed'; end if;
  return (select c.code from public.snappy_space_codes c where c.space_id = p_space);
end $$;

-- The caller's own name and details (null keeps them), after the code has changed too
create or replace function public.snappy_space_update_me(p_space uuid, p_name text, p_details jsonb) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(btrim(p_name, E' \t\r\n'), '') = '' then raise exception 'snappy_name_required'; end if;
  update public.snappy_space_members m set name = btrim(p_name, E' \t\r\n'), details = coalesce(p_details, m.details)
    where m.space_id = p_space and m.user_id = auth.uid();
  if not found then raise exception 'snappy_not_member'; end if;
end $$;

-- Refuses to leave a space without an admin; the lock on the space makes two admins leaving at once take turns
create or replace function public.snappy_space_keep_admin(p_space uuid, p_user uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform 1 from public.snappy_spaces s where s.id = p_space for update;
  if exists (select 1 from public.snappy_space_members m where m.space_id = p_space and m.user_id = p_user and m.role = 'admin' and m.status = 'approved')
    and not exists (select 1 from public.snappy_space_members m where m.space_id = p_space and m.user_id <> p_user and m.role = 'admin' and m.status = 'approved')
  then raise exception 'snappy_last_admin'; end if;
end $$;

-- Approve, send back to pending, or change a role; a null leaves that part as it is
create or replace function public.snappy_space_set_member(p_space uuid, p_user uuid, p_status text default null, p_role text default null) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if public.snappy_space_role(p_space) <> 'admin' then raise exception 'snappy_not_allowed'; end if;
  if p_status = 'pending' or p_role = 'member' then perform public.snappy_space_keep_admin(p_space, p_user); end if;
  update public.snappy_space_members m set status = coalesce(p_status, m.status), role = coalesce(p_role, m.role)
    where m.space_id = p_space and m.user_id = p_user;
  if not found then raise exception 'snappy_not_member'; end if;
end $$;

-- An admin removes anyone; a member, pending or not, can leave. Their rows stay
create or replace function public.snappy_space_remove_member(p_space uuid, p_user uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if p_user is distinct from auth.uid() and public.snappy_space_role(p_space) <> 'admin' then raise exception 'snappy_not_allowed'; end if;
  perform public.snappy_space_keep_admin(p_space, p_user);
  delete from public.snappy_space_members m where m.space_id = p_space and m.user_id = p_user;
  if not found then raise exception 'snappy_not_member'; end if;
end $$;

-- A new code, or null to stop anyone joining. Members stay
create or replace function public.snappy_space_set_code(p_space uuid, p_code text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if public.snappy_space_role(p_space) <> 'admin' then raise exception 'snappy_not_allowed'; end if;
  if p_code is null then
    delete from public.snappy_space_codes c where c.space_id = p_space;
    return;
  end if;
  if length(btrim(p_code, E' \t\r\n')) < 6 then raise exception 'snappy_bad_code'; end if;
  insert into public.snappy_space_codes (space_id, code) values (p_space, btrim(p_code, E' \t\r\n'))
    on conflict (space_id) do update set code = excluded.code;
exception when unique_violation then raise exception 'snappy_code_taken';
end $$;

-- Objects

-- Saves and deletes a batch: [{"id": "\"n1\"", "payload": {...}}], where id is the object's id as JSON text and a null payload deletes it.
-- Returns only what it refused, each with the reason and the row as it is on the server, so one refused change never holds back the rest:
-- the phone puts the server's row back (found false: removes it) and tells the app. With p_atomic the first refusal raises and nothing is saved.
-- Owner collections: the id is "<parentID>:<memberID>", in small letters, and the payload's parentID and memberID, and its id when it has one, have to say the same,
-- so a member has one row per parent and can't answer for someone else. Admins may write a member's row.
-- An app's own trigger on snappy_space_objects can refuse a change with any message; it comes back as the reason 'refused' with that message
create or replace function public.snappy_space_save(p_space uuid, p_collection text, p_version integer, p_changes jsonb, p_atomic boolean default false)
returns table (id text, reason text, message text, found boolean, version integer, payload jsonb, deleted boolean)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
declare
  v_user uuid := auth.uid();
  v_role text := public.snappy_space_role(p_space);
  v_rule public.snappy_space_rules;
  c jsonb;
  v_id text;
  v_payload jsonb;
  v_key text[];
  v_owner uuid;
  v_reason text;
  v_message text;
begin
  select * into v_rule from public.snappy_space_rules r where r.space_id = p_space and r.collection = p_collection;
  if not found then raise exception 'snappy_no_rule' using detail = p_collection; end if;
  for c in select value from jsonb_array_elements(p_changes) loop
    v_id := c ->> 'id';
    v_payload := nullif(c -> 'payload', 'null'::jsonb);
    v_owner := v_user;
    v_reason := null;
    v_message := null;
    if v_rule.write_rule = 'admin' and v_role <> 'admin' then
      v_reason := 'not_allowed';
    elsif v_rule.write_rule = 'owner' then
      v_key := regexp_match(v_id::jsonb #>> '{}', '^(.+):([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$');
      if v_key is null or (v_payload is not null and (coalesce(v_payload ->> 'id', v_key[1] || ':' || v_key[2]), v_payload ->> 'parentID', v_payload ->> 'memberID') is distinct from (v_key[1] || ':' || v_key[2], v_key[1], v_key[2])) then
        v_reason := 'bad_id';
      else
        v_owner := v_key[2]::uuid;
        if v_owner <> v_user and (v_role <> 'admin' or not exists (select 1 from public.snappy_space_members m where m.space_id = p_space and m.user_id = v_owner)) then
          v_reason := 'not_allowed';
        end if;
      end if;
    end if;
    if v_reason is null then
      begin
        insert into public.snappy_space_objects as o (space_id, collection, id, owner_id, payload, version, deleted)
          values (p_space, p_collection, v_id, v_owner, v_payload, p_version, v_payload is null)
          on conflict (space_id, collection, id) do update set payload = excluded.payload, version = excluded.version, deleted = excluded.deleted;
      exception when raise_exception then
        v_reason := case sqlerrm when 'snappy_newer_version' then 'newer_version' else 'refused' end;
        v_message := sqlerrm;
      end;
    end if;
    if v_reason is not null then
      if p_atomic then
        raise exception using message = 'snappy_' || v_reason,
          detail = case v_reason when 'newer_version' then (select o.version::text from public.snappy_space_objects o where o.space_id = p_space and o.collection = p_collection and o.id = v_id)
                                 when 'refused' then v_message else v_id end;
      end if;
      -- The row only if the caller may read it: 'own' rows of others stay hidden here too
      return query select v_id, v_reason, case v_reason when 'refused' then v_message end, o.id is not null, o.version, o.payload, o.deleted
        from (select 1) one left join public.snappy_space_objects o on o.space_id = p_space and o.collection = p_collection and o.id = v_id
          and (v_role = 'admin' or v_rule.read_rule = 'member' or (v_rule.read_rule = 'owner' and o.owner_id = v_user));
    end if;
  end loop;
end $$;

-- Changes after a position, deletes included, in transaction order, like snappy_pull. Pass the access text that came with the position:
-- when it no longer matches (a new admin, a changed rule) rows behind the position may have become visible or hidden, so it raises snappy_access_changed
create or replace function public.snappy_space_pull(
  p_space uuid,
  p_collection text,
  p_access text default null,
  p_after_xid xid8 default null,
  p_after_key bigint default 0,
  p_limit integer default 500
) returns table (id text, payload jsonb, version integer, deleted boolean, xid xid8, row_key bigint, access text)
language plpgsql stable security invoker set search_path = '' as $$
#variable_conflict use_column
declare
  v_access text := public.snappy_space_access(p_space, p_collection);
begin
  if p_after_xid is not null and p_access is distinct from v_access then raise exception 'snappy_access_changed' using detail = v_access; end if;
  return query select o.id, o.payload, o.version, o.deleted, o.xid, o.row_key, v_access from public.snappy_space_objects o
    where o.space_id = p_space and o.collection = p_collection
      and o.xid < pg_snapshot_xmin(pg_current_snapshot())
      and (o.xid, o.row_key) > (coalesce(p_after_xid, '0'::xid8), coalesce(p_after_key, 0))
    order by o.xid, o.row_key
    limit p_limit;
end $$;

-- snappy_query for a space: the same conditions, sorts and ties
create or replace function public.snappy_space_query(
  p_space uuid,
  p_collection text,
  p_conditions jsonb default '[]',
  p_sorts jsonb default '[]',
  p_limit integer default null,
  p_offset integer default 0
) returns table (id text, payload jsonb, version integer, deleted boolean)
language plpgsql stable security invoker set search_path = '' as $$
#variable_conflict use_column
declare
  s jsonb;
  ordering text := '';
begin
  perform public.snappy_space_access(p_space, p_collection);
  for s in select value from jsonb_array_elements(coalesce(p_sorts, '[]'::jsonb)) loop
    ordering := ordering || format('public.snappy_value(payload #> %L::text[]) %s, ',
      (select coalesce(array_agg(key order by ord), '{}') from jsonb_array_elements_text(s -> 'path') with ordinality as k(key, ord))::text,
      case when (s ->> 'desc')::boolean then 'desc' else 'asc' end);
  end loop;
  return query execute format(
    'select id, payload, version, deleted from public.snappy_space_objects
     where space_id = $1 and collection = $2 and not deleted and public.snappy_matches(payload, $3)
     order by %s (case when jsonb_typeof(id::jsonb) in (''object'', ''array'')
                       then row(2, 0, convert_to(id, ''UTF8''))::public.snappy_value
                       else public.snappy_value(id::jsonb) end),
              convert_to(id, %L)
     limit $4 offset $5', ordering, 'UTF8')
    using p_space, p_collection, p_conditions, p_limit, coalesce(p_offset, 0);
end $$;

create or replace function public.snappy_space_count(p_space uuid, p_collection text, p_conditions jsonb default '[]') returns bigint
language plpgsql stable security invoker set search_path = '' as $$
begin
  perform public.snappy_space_access(p_space, p_collection);
  return (select count(*) from public.snappy_space_objects o
    where o.space_id = p_space and o.collection = p_collection and not o.deleted and public.snappy_matches(o.payload, p_conditions));
end $$;

-- Setup

-- Makes a space with its code and rules: {"Game": {"read": "member", "write": "admin"}, ...}. For the SQL editor or the service role, never a phone.
-- The first admin joins with the code like anyone else, then:
--   update public.snappy_space_members set role = 'admin', status = 'approved' where space_id = '...' and user_id = '...';
create or replace function public.snappy_space_create(p_name text, p_code text, p_rules jsonb) returns uuid
language plpgsql security invoker set search_path = '' as $$
declare
  v_space uuid;
begin
  if length(btrim(p_code, E' \t\r\n')) < 6 then raise exception 'snappy_bad_code'; end if;
  insert into public.snappy_spaces (name) values (p_name) returning id into v_space;
  insert into public.snappy_space_codes (space_id, code) values (v_space, btrim(p_code, E' \t\r\n'));
  insert into public.snappy_space_rules (space_id, collection, read_rule, write_rule)
    select v_space, r.key, r.value ->> 'read', r.value ->> 'write' from jsonb_each(p_rules) r;
  return v_space;
end $$;

-- Supabase lets every role run a new function by default
revoke all on function public.snappy_space_roles(), public.snappy_space_reads(), public.snappy_space_role(uuid), public.snappy_space_access(uuid, text),
  public.snappy_space_join(text, text, jsonb), public.snappy_space_mine(), public.snappy_space_people(uuid), public.snappy_space_code(uuid), public.snappy_space_update_me(uuid, text, jsonb), public.snappy_space_keep_admin(uuid, uuid),
  public.snappy_space_set_member(uuid, uuid, text, text), public.snappy_space_remove_member(uuid, uuid), public.snappy_space_set_code(uuid, text),
  public.snappy_space_save(uuid, text, integer, jsonb, boolean), public.snappy_space_pull(uuid, text, text, xid8, bigint, integer),
  public.snappy_space_query(uuid, text, jsonb, jsonb, integer, integer), public.snappy_space_count(uuid, text, jsonb),
  public.snappy_space_create(text, text, jsonb) from public, anon, authenticated;
grant execute on function public.snappy_space_roles(), public.snappy_space_reads(), public.snappy_space_role(uuid), public.snappy_space_access(uuid, text),
  public.snappy_space_join(text, text, jsonb), public.snappy_space_mine(), public.snappy_space_people(uuid), public.snappy_space_code(uuid), public.snappy_space_update_me(uuid, text, jsonb),
  public.snappy_space_set_member(uuid, uuid, text, text), public.snappy_space_remove_member(uuid, uuid), public.snappy_space_set_code(uuid, text),
  public.snappy_space_save(uuid, text, integer, jsonb, boolean), public.snappy_space_pull(uuid, text, text, xid8, bigint, integer),
  public.snappy_space_query(uuid, text, jsonb, jsonb, integer, integer), public.snappy_space_count(uuid, text, jsonb) to authenticated;
