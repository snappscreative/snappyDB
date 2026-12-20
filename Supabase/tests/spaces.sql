-- Tests for spaces.sql: psql -v ON_ERROR_STOP=1 -f Supabase/tests/spaces.sql, on a database with auth-stub.sql, schema.sql and spaces.sql
\set QUIET on
\pset tuples_only on

-- Helpers, outside the schema under test
create schema t;
grant usage on schema t to authenticated, anon;
create function t.u(n integer) returns uuid language sql immutable as $$ select ('00000000-0000-0000-0000-00000000000' || n)::uuid $$;
create function t.as_user(n integer) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', t.u(n))::text, false) $$;
-- Runs a statement that has to raise, and returns "message|detail"
create function t.refusal(sql text) returns text language plpgsql as $$
declare d text;
begin
  execute sql;
  return 'nothing raised';
exception when others then
  get stacked diagnostics d = pg_exception_detail;
  return sqlerrm || case when d <> '' then '|' || d else '' end;
end $$;
create function t.is(got anyelement, want anyelement, what text) returns void language plpgsql as $$
begin
  if got is distinct from want then raise exception 'FAILED %: got %, want %', what, got, want; end if;
end $$;
create function t.own(parent text, n integer, answer text) returns jsonb language sql as $$
  select jsonb_build_object('id', to_jsonb(parent || ':' || t.u(n))::text,
    'payload', jsonb_build_object('id', parent || ':' || t.u(n), 'parentID', parent, 'memberID', t.u(n), 'response', answer)) $$;
create table t.ids (space uuid, other uuid);
grant select on t.ids to authenticated;
create function t.s() returns uuid language sql stable as $$ select space from t.ids $$;

insert into auth.users select t.u(n) from generate_series(1, 6) n on conflict do nothing;
insert into t.ids select
  public.snappy_space_create('Indoor league', 'WINTER-26', '{"Game": {"read": "member", "write": "admin"}, "Rsvp": {"read": "member", "write": "owner"}, "Rating": {"read": "owner", "write": "owner"}, "Audit": {"read": "admin", "write": "admin"}, "Chat": {"read": "member", "write": "member"}}'),
  public.snappy_space_create('Another club', 'OTHER-26', '{"Game": {"read": "member", "write": "admin"}}');

set role authenticated;

-- Joining: only through the code, pending, and pending reads nothing
select t.as_user(1);
select t.is(t.refusal($$select * from public.snappy_space_join('WINTER-25', 'Org')$$), 'snappy_wrong_code', 'wrong code');
select t.is(t.refusal($$select * from public.snappy_space_join('WINTER-26', '  ')$$), 'snappy_name_required', 'blank name');
select t.is((select role || '/' || status from public.snappy_space_join(E' winter-26\n', ' Org ', '{"mobile": "555-0101"}')), 'member/pending', 'sloppy code joins as pending');
select t.is((select name from public.snappy_space_members), 'Org', 'trimmed name');
select t.is(left(t.refusal($$insert into public.snappy_space_members (space_id, user_id, name) values (t.s(), t.u(1), 'x')$$), 17), 'permission denied', 'no joining without the code');
select t.is(left(t.refusal($$update public.snappy_space_members set role = 'admin', status = 'approved'$$), 17), 'permission denied', 'no approving yourself');
select t.is(left(t.refusal($$select public.snappy_space_create('Mine', 'MINE-26', '{}')$$), 17), 'permission denied', 'no creating spaces from a phone');
select t.is(t.refusal($$select public.snappy_space_set_member(t.s(), t.u(1), 'approved', 'admin')$$), 'snappy_pending', 'pending cannot approve');
select t.is(t.refusal($$select * from public.snappy_space_pull(t.s(), 'Game')$$), 'snappy_pending', 'pending pull');
select t.is(t.refusal($$select * from public.snappy_space_query(t.s(), 'Game')$$), 'snappy_pending', 'pending query');
select t.is(t.refusal($$select public.snappy_space_count(t.s(), 'Game')$$), 'snappy_pending', 'pending count');
select t.is(t.refusal($$select * from public.snappy_space_save(t.s(), 'Chat', 1, '[]')$$), 'snappy_pending', 'pending save');
select t.is((select count(*) from public.snappy_spaces), 1::bigint, 'pending sees the space it asked to join');
select t.is((select count(*) from public.snappy_space_codes) + (select count(*) from public.snappy_space_rules), 0::bigint, 'pending sees no code or rules');
select t.as_user(6);
select t.is(t.refusal($$select * from public.snappy_space_pull(t.s(), 'Game')$$), 'snappy_not_member', 'stranger pull');
select t.is((select count(*) from public.snappy_spaces) + (select count(*) from public.snappy_space_members), 0::bigint, 'stranger sees nothing');
select t.as_user(2); select from public.snappy_space_join('WINTER-26', 'Two', '{"mobile": "555-0102"}');
select t.as_user(3); select from public.snappy_space_join('WINTER-26', 'Three', '{"mobile": "555-0103"}');

reset role;
update public.snappy_space_members set role = 'admin', status = 'approved' where user_id = t.u(1);
set role authenticated;

-- Approval, and joining again
select t.as_user(1);
select public.snappy_space_set_member(t.s(), t.u(2), 'approved');
select public.snappy_space_set_member(t.s(), t.u(3), 'approved');
select t.is((select role || '/' || status from public.snappy_space_join('WINTER-26', 'Organiser')), 'admin/approved', 'joining again keeps the role and the approval');
select t.is((select count(*) from public.snappy_space_members where details ? 'mobile'), 3::bigint, 'the admin sees every number');
select t.as_user(2);
select t.is((select string_agg(details ->> 'mobile', ',') from public.snappy_space_members), '555-0102', 'a member sees only their own number');
select t.is((select space_name || '/' || status || '/' || name from public.snappy_space_mine()), 'Indoor league/approved/Two', 'my spaces');
select t.is(t.refusal($$select * from public.snappy_space_people(t.s())$$), 'snappy_not_allowed', 'a member cannot list people');
select t.is(t.refusal($$select public.snappy_space_code(t.s())$$), 'snappy_not_allowed', 'a member cannot read the code');
select t.is(t.refusal($$select public.snappy_space_set_member(t.s(), t.u(2), null, 'admin')$$), 'snappy_not_allowed', 'a member cannot change roles');
select t.is(t.refusal($$select public.snappy_space_remove_member(t.s(), t.u(3))$$), 'snappy_not_allowed', 'a member cannot remove others');
select t.is(t.refusal($$select public.snappy_space_set_code(t.s(), 'HACKED-26')$$), 'snappy_not_allowed', 'a member cannot change the code');

-- Rules: members read what the admin writes
select t.as_user(1);
select t.is((select string_agg(name || ' ' || (details ->> 'mobile'), ',') from public.snappy_space_people(t.s())), 'Organiser 555-0101,Two 555-0102,Three 555-0103', 'the admin lists people');
select t.is(public.snappy_space_code(t.s()), 'WINTER-26', 'the admin reads the code');
select t.is((select count(*) from public.snappy_space_save(t.s(), 'Game', 1, '[{"id": "\"g1\"", "payload": {"id": "g1", "n": 1}}, {"id": "\"g2\"", "payload": {"id": "g2", "n": 2}}]')), 0::bigint, 'the admin writes games');
select t.is(t.refusal($$select * from public.snappy_space_save(t.s(), 'Gmae', 1, '[]')$$), 'snappy_no_rule|Gmae', 'a misspelled collection is closed');
select t.as_user(2);
select t.is((select string_agg(id, ',') from public.snappy_space_pull(t.s(), 'Game')), '"g1","g2"', 'a member pulls the games');
select t.is((select string_agg(id, ',') from public.snappy_space_query(t.s(), 'Game', '[{"path":["n"],"op":"ge","value":1}]', '[{"path":["n"],"desc":true}]')), '"g2","g1"', 'a member queries the games');
select t.is(public.snappy_space_count(t.s(), 'Game', '[{"path":["n"],"op":"gt","value":1}]'), 1::bigint, 'count');
select t.is(t.refusal($$select * from public.snappy_space_pull(t.s(), 'Audit')$$), 'snappy_not_allowed|Audit', 'an admin collection');
select t.is(left(t.refusal($$insert into public.snappy_space_objects (space_id, collection, id) values (t.s(), 'Game', '"g9"')$$), 17), 'permission denied', 'no direct writes');
select t.is(t.refusal($$select * from public.snappy_space_pull((select other from t.ids), 'Game')$$), 'snappy_not_member', 'another space');

-- Fix 1: one refused change doesn't hold back the rest, and comes back with the server's row
select t.is((select string_agg(concat_ws(' ', id, reason, found, payload ->> 'n'), ',') from public.snappy_space_save(t.s(), 'Game', 1, '[{"id": "\"g1\"", "payload": {"id": "g1", "n": 99}}, {"id": "\"g9\"", "payload": {"id": "g9"}}]')),
  '"g1" not_allowed t 1,"g9" not_allowed f', 'refused, with the row to put back');
select t.is((select string_agg(id || ' ' || reason, ',') from public.snappy_space_save(t.s(), 'Rsvp', 1, jsonb_build_array(t.own('n1', 3, 'yes'), t.own('n1', 2, 'yes')))),
  '"n1:00000000-0000-0000-0000-000000000003" not_allowed', 'only the other player''s answer is refused');
select t.is((select count(*) from public.snappy_space_query(t.s(), 'Rsvp')), 1::bigint, 'the allowed change in the same batch was saved');
select t.is(t.refusal($$select * from public.snappy_space_save(t.s(), 'Rsvp', 1, jsonb_build_array(t.own('n2', 2, 'yes'), t.own('n2', 3, 'yes')), true)$$),
  'snappy_not_allowed|"n2:00000000-0000-0000-0000-000000000003"', 'atomic raises');
select t.is(public.snappy_space_count(t.s(), 'Rsvp', '[{"path":["parentID"],"op":"eq","value":"n2"}]'), 0::bigint, 'atomic saved nothing');

-- Fix 5: one row per member and parent, whatever the phone sends
select t.is((select string_agg(reason, ',') from public.snappy_space_save(t.s(), 'Rsvp', 1, jsonb_build_array(
    jsonb_set(t.own('n1', 2, 'yes'), '{id}', '"\"extra\""'),
    jsonb_set(t.own('fake', 2, 'yes'), '{payload,parentID}', '"n1"'),
    jsonb_set(t.own('n1', 2, 'yes'), '{payload,memberID}', to_jsonb(t.u(3))),
    jsonb_set(t.own('n1', 2, 'yes'), '{payload,id}', '"n1:x"'),
    t.own('n1', 2, 'yes') #- '{payload,memberID}'))), 'bad_id,bad_id,bad_id,bad_id,bad_id', 'extra or mislabelled answers');
select t.is((select count(*) from public.snappy_space_save(t.s(), 'Rsvp', 1, jsonb_build_array(t.own('n1', 2, 'yes') #- '{payload,id}'))), 0::bigint, 'a payload may leave the id out');
select from public.snappy_space_save(t.s(), 'Rsvp', 1, jsonb_build_array(t.own('n1', 2, 'no')));
select t.is((select string_agg(payload ->> 'response', ',') from public.snappy_space_query(t.s(), 'Rsvp')), 'no', 'answering again replaces the answer');
select t.as_user(3);
select from public.snappy_space_save(t.s(), 'Rsvp', 1, jsonb_build_array(t.own('n1', 3, 'yes')));
select t.is(public.snappy_space_count(t.s(), 'Rsvp'), 2::bigint, 'members see each other''s answers');
select t.as_user(1);
select t.is((select count(*) from public.snappy_space_save(t.s(), 'Rsvp', 1, jsonb_build_array(t.own('n1', 3, 'maybe')))), 0::bigint, 'the admin may correct an answer');
select t.is((select reason from public.snappy_space_save(t.s(), 'Rsvp', 1, jsonb_build_array(t.own('n1', 6, 'yes')))), 'not_allowed', 'but not for someone outside the space');

-- Ratings: the owner and the admins only
select t.as_user(2); select from public.snappy_space_save(t.s(), 'Rating', 1, jsonb_build_array(t.own('n1', 2, '5')));
select t.as_user(3); select from public.snappy_space_save(t.s(), 'Rating', 1, jsonb_build_array(t.own('n1', 3, '2')));
select t.is((select string_agg(payload ->> 'response', ',') from public.snappy_space_pull(t.s(), 'Rating')), '2', 'a member pulls only their own rating');
select t.is((select count(*) from public.snappy_space_objects where collection = 'Rating'), 1::bigint, 'the table itself hides the others');
select t.is((select concat_ws(' ', reason, found) from public.snappy_space_save(t.s(), 'Rating', 1, jsonb_build_array(t.own('n1', 2, '1')))), 'not_allowed f', 'a refusal doesn''t show a hidden row');
select t.as_user(1);
select t.is(public.snappy_space_count(t.s(), 'Rating'), 2::bigint, 'the admin counts them all');

-- Fix 3: a new role needs a pull from the start. Member 3's own rating is the newest row, so member 2's is behind their position
select t.as_user(3);
create temp table pos as select xid, row_key, access from public.snappy_space_pull(t.s(), 'Rating') order by xid desc, row_key desc limit 1;
select t.is((select count(*) from pos, public.snappy_space_pull(t.s(), 'Rating', pos.access, pos.xid, pos.row_key)), 0::bigint, 'nothing new at the position');
select t.as_user(1); select public.snappy_space_set_member(t.s(), t.u(3), null, 'admin');
select t.as_user(3);
select t.is(t.refusal($$select p.* from pos, public.snappy_space_pull(t.s(), 'Rating', pos.access, pos.xid, pos.row_key) p$$), 'snappy_access_changed|all', 'a promotion invalidates the position');
select t.is((select count(*) from public.snappy_space_pull(t.s(), 'Rating')), 2::bigint, 'a pull from the start has everything');
select t.is((select count(*) from public.snappy_space_pull(t.s(), 'Game', 'all', '0')), 2::bigint, 'a collection whose access is the same keeps its position');
select t.as_user(1); select public.snappy_space_set_member(t.s(), t.u(3), null, 'member');

-- Deletes are markers, and versions hold
select from public.snappy_space_save(t.s(), 'Game', 2, '[{"id": "\"g2\"", "payload": null}, {"id": "\"g1\"", "payload": {"id": "g1", "n": 10}}]');
select t.is((select string_agg(id, ',') from public.snappy_space_query(t.s(), 'Game')), '"g1"', 'a deleted game is gone from queries');
select t.is((select string_agg(id || deleted, ',') from public.snappy_space_pull(t.s(), 'Game')), '"g1"false,"g2"true', 'and a marker in a pull');
select t.is((select concat_ws(' ', reason, version, payload ->> 'n') from public.snappy_space_save(t.s(), 'Game', 1, '[{"id": "\"g1\"", "payload": {"id": "g1", "n": 0}}]')), 'newer_version 2 10', 'an older app cannot replace a newer row');
select t.is(t.refusal($$select * from public.snappy_space_save(t.s(), 'Game', 1, '[{"id": "\"g1\"", "payload": {"id": "g1"}}]', true)$$), 'snappy_newer_version|2', 'atomic, with the version');

-- An app's own trigger refuses a change with its reason
reset role;
create function t.close() returns trigger language plpgsql as $$ begin
  if new.collection = 'Rsvp' and new.payload ->> 'parentID' = 'past' then raise exception 'rsvp_closed'; end if; return new; end $$;
create trigger t_close before insert or update on public.snappy_space_objects for each row execute function t.close();
set role authenticated;
select t.as_user(2);
select t.is((select string_agg(concat_ws(' ', reason, message), ',') from public.snappy_space_save(t.s(), 'Rsvp', 1, jsonb_build_array(t.own('past', 2, 'yes'), t.own('n3', 2, 'yes')))), 'refused rsvp_closed', 'a closed night');
select t.is(public.snappy_space_count(t.s(), 'Rsvp', '[{"path":["parentID"],"op":"eq","value":"n3"}]'), 1::bigint, 'the open night was saved');

-- Member collections: anyone writes
select t.is((select count(*) from public.snappy_space_save(t.s(), 'Chat', 1, '[{"id": "\"c1\"", "payload": {"id": "c1"}}]')), 0::bigint, 'a member writes to a member collection');

-- Codes
select t.as_user(1);
select t.is(t.refusal($$select public.snappy_space_set_code(t.s(), 'abc')$$), 'snappy_bad_code', 'short code');
select t.is(t.refusal($$select public.snappy_space_set_code(t.s(), 'other-26')$$), 'snappy_code_taken', 'another space''s code');
select public.snappy_space_set_code(t.s(), 'SPRING-27');
select t.as_user(4);
select t.is(t.refusal($$select * from public.snappy_space_join('WINTER-26', 'Four')$$), 'snappy_wrong_code', 'the old code stops working');
select t.is((select status from public.snappy_space_join('SPRING-27', 'Four')), 'pending', 'the new one works');
select public.snappy_space_update_me(t.s(), 'Four B', '{"mobile": "555-0104"}');
select public.snappy_space_remove_member(t.s(), t.u(4));
select t.is((select count(*) from public.snappy_space_members), 0::bigint, 'a pending member can leave');
select t.as_user(1); select public.snappy_space_set_code(t.s(), null);
select t.as_user(4);
select t.is(t.refusal($$select * from public.snappy_space_join('SPRING-27', 'Four')$$), 'snappy_wrong_code', 'no code, no joining');

-- Fix 4: a removed member is told, instead of getting no rows
select t.as_user(1);
select t.is(t.refusal($$select public.snappy_space_remove_member(t.s(), t.u(1))$$), 'snappy_last_admin', 'the last admin cannot leave');
select t.is(t.refusal($$select public.snappy_space_set_member(t.s(), t.u(1), null, 'member')$$), 'snappy_last_admin', 'or step down');
select public.snappy_space_set_member(t.s(), t.u(2), 'pending');
select public.snappy_space_remove_member(t.s(), t.u(3));
select t.as_user(2);
select t.is(t.refusal($$select * from public.snappy_space_pull(t.s(), 'Game')$$), 'snappy_pending', 'sent back to pending');
select t.is((select count(*) from public.snappy_space_objects), 0::bigint, 'and the table is empty for them');
select t.as_user(3);
select t.is(t.refusal($$select * from public.snappy_space_pull(t.s(), 'Game', 'all', '1')$$), 'snappy_not_member', 'removed');
select t.is(t.refusal($$select * from public.snappy_space_save(t.s(), 'Rsvp', 1, '[]')$$), 'snappy_not_member', 'removed, writing');

-- Nobody signed in, and users deleted
reset role; set role anon;
select set_config('request.jwt.claims', '', false);
select t.is(left(t.refusal($$select * from public.snappy_space_join('WINTER-26', 'x')$$), 17), 'permission denied', 'anon cannot join');
select t.is(left(t.refusal($$select * from public.snappy_space_members$$), 17), 'permission denied', 'anon cannot read');
reset role;
delete from auth.users where id = t.u(3);
select t.is((select count(*) from public.snappy_space_objects where id like '%0003"' and owner_id is null), 2::bigint, 'a deleted user''s rows stay, without an owner');

-- Every function has its search path fixed
select t.is((select string_agg(p.proname, ',') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname like 'snappy%' and not coalesce(p.proconfig::text like '%search_path%', false)), null::text, 'search_path');
\echo spaces.sql: all tests pass
