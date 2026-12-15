-- SparKorb – Familien-Synchronisation
--
-- Einmal im Supabase-Dashboard unter "SQL Editor" einfügen und "Run" drücken.
-- Das Skript kann gefahrlos noch einmal ausgeführt werden (z. B. nach einem Update).
--
-- Aufbau:
--   sk_families  Familie mit geheimem Familien-Code
--   sk_members   wer (anonymes Handy-Konto) zu welcher Familie gehört, mit Anzeigename
--   sk_lists     geteilte Einkaufslisten   (Inhalt als JSON von der App)
--   sk_items     Einträge der Listen       (Inhalt als JSON von der App)
--   sk_removed   aus der Familie entfernte Handys (treten nicht von selbst wieder bei)
--   sk_prices    selbst im Laden eingetragene Preise (Inhalt als JSON von der App)
--
-- Sicherheit: Auf die Tabellen gibt es KEINEN direkten Zugriff (RLS ohne Policies,
-- Rechte entzogen). Alles läuft über die Funktionen unten, die jedes Mal prüfen,
-- ob das anfragende Handy Mitglied der Familie ist.

create extension if not exists pgcrypto with schema extensions;

-- ------------------------------------------------------------------ Tabellen

create table if not exists public.sk_families (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  join_code   text not null unique,
  created_at  timestamptz not null default now()
);

create table if not exists public.sk_members (
  family_id     uuid not null references public.sk_families (id) on delete cascade,
  user_id       uuid not null references auth.users (id) on delete cascade,
  display_name  text not null,
  joined_at     timestamptz not null default now(),
  primary key (family_id, user_id)
);

create table if not exists public.sk_lists (
  id          text primary key,
  family_id   uuid not null references public.sk_families (id) on delete cascade,
  data        jsonb not null,
  updated_at  bigint not null,          -- Zeitstempel der App (ms) für "neueste Änderung gewinnt"
  changed_at  timestamptz not null default clock_timestamp()  -- Serverzeit für den Abgleich
);
create index if not exists sk_lists_family_changed on public.sk_lists (family_id, changed_at);

create table if not exists public.sk_items (
  id          text primary key,
  family_id   uuid not null references public.sk_families (id) on delete cascade,
  list_id     text not null,
  data        jsonb not null,
  updated_at  bigint not null,
  changed_at  timestamptz not null default clock_timestamp()
);
create index if not exists sk_items_family_changed on public.sk_items (family_id, changed_at);

-- Seit 0.10: Wer entfernt (oder von sich selbst auf einem neuen Handy übernommen)
-- wurde, tritt nicht mehr automatisch wieder bei – nur mit einer neuen Einladung.
create table if not exists public.sk_removed (
  family_id   uuid not null references public.sk_families (id) on delete cascade,
  user_id     uuid not null,
  removed_at  timestamptz not null default now(),
  primary key (family_id, user_id)
);

-- Seit 0.11: selbst im Laden eingetragene Preise, für die ganze Familie sichtbar.
create table if not exists public.sk_prices (
  id          text primary key,
  family_id   uuid not null references public.sk_families (id) on delete cascade,
  data        jsonb not null,
  updated_at  bigint not null,
  changed_at  timestamptz not null default clock_timestamp()
);
create index if not exists sk_prices_family_changed on public.sk_prices (family_id, changed_at);

alter table public.sk_families enable row level security;
alter table public.sk_members  enable row level security;
alter table public.sk_lists    enable row level security;
alter table public.sk_items    enable row level security;
alter table public.sk_removed  enable row level security;
alter table public.sk_prices   enable row level security;

revoke all on public.sk_families, public.sk_members, public.sk_lists, public.sk_items,
              public.sk_removed, public.sk_prices
  from anon, authenticated;

-- ------------------------------------------------------------------ Hilfsfunktionen

-- 10 Zeichen aus 32 gut lesbaren Zeichen (ohne 0/O, 1/I) = 50 Bit Zufall.
create or replace function public.sk_new_code()
returns text
language plpgsql
volatile
set search_path = ''
as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  bytes bytea := extensions.gen_random_bytes(10);
  code text := '';
begin
  for i in 0..9 loop
    code := code || substr(alphabet, (get_byte(bytes, i) % 32) + 1, 1);
  end loop;
  return code;
end
$$;

create or replace function public.sk_is_member(p_family uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.sk_members m
     where m.family_id = p_family and m.user_id = auth.uid()
  );
$$;

create or replace function public.sk_clean_name(p text)
returns text
language sql
immutable
set search_path = ''
as $$
  select left(coalesce(nullif(btrim(p), ''), 'Familienmitglied'), 40);
$$;

-- ------------------------------------------------------------------ Familie

create or replace function public.sk_create_family(p_name text, p_display_name text)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id   uuid;
  v_code text;
  v_name text := left(coalesce(nullif(btrim(p_name), ''), 'Familie'), 60);
begin
  if auth.uid() is null then
    raise exception 'SK_NO_AUTH';
  end if;
  loop
    v_code := public.sk_new_code();
    exit when not exists (select 1 from public.sk_families f where f.join_code = v_code);
  end loop;
  insert into public.sk_families (name, join_code)
       values (v_name, v_code)
    returning id into v_id;
  insert into public.sk_members (family_id, user_id, display_name)
       values (v_id, auth.uid(), public.sk_clean_name(p_display_name));
  return json_build_object('family_id', v_id, 'name', v_name, 'join_code', v_code);
end
$$;

-- p_manual = false: automatischer Wiederbeitritt der App (z. B. nach verlorener
-- Anmeldung). Der klappt nicht für entfernte Handys; eine Einladung schon.
drop function if exists public.sk_join_family(text, text);
create or replace function public.sk_join_family(p_code text, p_display_name text,
                                                 p_manual boolean default true)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_code text := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  v_fam  public.sk_families%rowtype;
begin
  if auth.uid() is null then
    raise exception 'SK_NO_AUTH';
  end if;
  select * into v_fam from public.sk_families f where f.join_code = v_code;
  if not found then
    raise exception 'SK_BAD_CODE';
  end if;
  if exists (select 1 from public.sk_removed r
              where r.family_id = v_fam.id and r.user_id = auth.uid()) then
    if not coalesce(p_manual, true) then
      raise exception 'SK_REMOVED';
    end if;
    delete from public.sk_removed r where r.family_id = v_fam.id and r.user_id = auth.uid();
  end if;
  insert into public.sk_members (family_id, user_id, display_name)
       values (v_fam.id, auth.uid(), public.sk_clean_name(p_display_name))
  on conflict (family_id, user_id) do update set display_name = excluded.display_name;
  return json_build_object('family_id', v_fam.id, 'name', v_fam.name, 'join_code', v_fam.join_code);
end
$$;

create or replace function public.sk_rename_member(p_family uuid, p_display_name text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.sk_members m
     set display_name = public.sk_clean_name(p_display_name)
   where m.family_id = p_family and m.user_id = auth.uid();
end
$$;

-- Verlassen; die Familie verschwindet mit dem letzten Mitglied.
create or replace function public.sk_leave_family(p_family uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from public.sk_members m
   where m.family_id = p_family and m.user_id = auth.uid();
  delete from public.sk_families f
   where f.id = p_family
     and not exists (select 1 from public.sk_members m where m.family_id = f.id);
end
$$;

-- Familie bearbeiten (seit 0.10). Jedes Mitglied darf das – auch dann, wenn das
-- Handy des Gründers verloren gegangen ist.

-- Mitglied entfernen. Die Familie verschwindet mit dem letzten Mitglied.
create or replace function public.sk_remove_member(p_family uuid, p_user uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  delete from public.sk_members m where m.family_id = p_family and m.user_id = p_user;
  if p_user <> auth.uid() then
    insert into public.sk_removed (family_id, user_id) values (p_family, p_user)
    on conflict (family_id, user_id) do update set removed_at = now();
  end if;
  delete from public.sk_families f
   where f.id = p_family
     and not exists (select 1 from public.sk_members m where m.family_id = f.id);
end
$$;

-- „Das bin ich“: Nach neuem Handy oder gelöschten App-Daten übernimmt das neue
-- Konto Namen und Beitrittsdatum des alten Eintrags; der alte verschwindet.
-- Die Zuteilungen („Wer besorgt’s?“) hängt die App danach selbst um.
create or replace function public.sk_take_over_member(p_family uuid, p_old uuid)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.sk_members%rowtype;
begin
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  if p_old = auth.uid() then
    raise exception 'SK_BAD_DATA';
  end if;
  select * into v_old from public.sk_members m
   where m.family_id = p_family and m.user_id = p_old;
  if not found then
    raise exception 'SK_NOT_FOUND';
  end if;
  update public.sk_members m
     set display_name = v_old.display_name,
         joined_at = least(m.joined_at, v_old.joined_at)
   where m.family_id = p_family and m.user_id = auth.uid();
  delete from public.sk_members m where m.family_id = p_family and m.user_id = p_old;
  insert into public.sk_removed (family_id, user_id) values (p_family, p_old)
  on conflict (family_id, user_id) do update set removed_at = now();
  return json_build_object('name', v_old.display_name);
end
$$;

create or replace function public.sk_rename_family(p_family uuid, p_name text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  update public.sk_families f
     set name = left(coalesce(nullif(btrim(p_name), ''), 'Familie'), 60)
   where f.id = p_family;
end
$$;

-- Neuer Familien-Code: Alte Einladungen gelten danach nicht mehr.
create or replace function public.sk_new_join_code(p_family uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_code text;
begin
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  loop
    v_code := public.sk_new_code();
    exit when not exists (select 1 from public.sk_families f where f.join_code = v_code);
  end loop;
  update public.sk_families f set join_code = v_code where f.id = p_family;
  return v_code;
end
$$;

-- ------------------------------------------------------------------ Abgleich

-- Änderungen der App speichern. Pro Eintrag gewinnt der neueste Zeitstempel ("upd").
create or replace function public.sk_push(p_family uuid, p_lists jsonb, p_items jsonb)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_lists jsonb := coalesce(p_lists, '[]'::jsonb);
  v_items jsonb := coalesce(p_items, '[]'::jsonb);
  n_lists int := 0;
  n_items int := 0;
begin
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  if jsonb_typeof(v_lists) <> 'array' or jsonb_typeof(v_items) <> 'array' then
    raise exception 'SK_BAD_DATA';
  end if;
  if jsonb_array_length(v_lists) + jsonb_array_length(v_items) > 2000 then
    raise exception 'SK_TOO_MANY';
  end if;

  insert into public.sk_lists as t (id, family_id, data, updated_at)
  select distinct on (e->>'id') e->>'id', p_family, e, (e->>'upd')::bigint
    from jsonb_array_elements(v_lists) as e
   where jsonb_typeof(e) = 'object' and e ? 'id' and e ? 'upd' and length(e::text) <= 4000
   order by e->>'id', (e->>'upd')::bigint desc
  on conflict (id) do update
     set data = excluded.data,
         updated_at = excluded.updated_at,
         changed_at = clock_timestamp()
   where t.family_id = excluded.family_id and t.updated_at < excluded.updated_at;
  get diagnostics n_lists = row_count;

  insert into public.sk_items as t (id, family_id, list_id, data, updated_at)
  select distinct on (e->>'id') e->>'id', p_family, e->>'list', e, (e->>'upd')::bigint
    from jsonb_array_elements(v_items) as e
   where jsonb_typeof(e) = 'object' and e ? 'id' and e ? 'upd' and e ? 'list'
     and length(e::text) <= 8000
   order by e->>'id', (e->>'upd')::bigint desc
  on conflict (id) do update
     set list_id = excluded.list_id,
         data = excluded.data,
         updated_at = excluded.updated_at,
         changed_at = clock_timestamp()
   where t.family_id = excluded.family_id and t.updated_at < excluded.updated_at;
  get diagnostics n_items = row_count;

  -- Gelöschte Einträge nach 60 Tagen endgültig entfernen.
  delete from public.sk_items i
   where i.family_id = p_family
     and coalesce((i.data->>'del')::boolean, false)
     and i.changed_at < now() - interval '60 days';

  return json_build_object('lists', n_lists, 'items', n_items);
end
$$;

-- Alles holen, was sich seit p_since geändert hat (p_since leer = alles).
create or replace function public.sk_pull(p_family uuid, p_since timestamptz default null)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_now   timestamptz := clock_timestamp();
  v_since timestamptz := coalesce(p_since, '-infinity'::timestamptz);
begin
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  return json_build_object(
    'now', v_now,
    'family', (select json_build_object('id', f.id, 'name', f.name, 'join_code', f.join_code)
                 from public.sk_families f where f.id = p_family),
    'members', coalesce((select json_agg(json_build_object('id', m.user_id, 'name', m.display_name,
                                                           'joined', m.joined_at)
                                         order by m.joined_at)
                           from public.sk_members m where m.family_id = p_family), '[]'::json),
    'lists', coalesce((select json_agg(l.data order by l.changed_at)
                         from public.sk_lists l
                        where l.family_id = p_family and l.changed_at > v_since), '[]'::json),
    'items', coalesce((select json_agg(i.data order by i.changed_at)
                         from public.sk_items i
                        where i.family_id = p_family and i.changed_at > v_since), '[]'::json)
  );
end
$$;

-- ------------------------------------------------------------------ Eigene Preise

-- Eigene Preise speichern. Pro Preis gewinnt der neueste Zeitstempel ("upd").
create or replace function public.sk_push_prices(p_family uuid, p_prices jsonb)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prices jsonb := coalesce(p_prices, '[]'::jsonb);
  n int := 0;
begin
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  if jsonb_typeof(v_prices) <> 'array' then
    raise exception 'SK_BAD_DATA';
  end if;
  if jsonb_array_length(v_prices) > 2000 then
    raise exception 'SK_TOO_MANY';
  end if;

  insert into public.sk_prices as t (id, family_id, data, updated_at)
  select distinct on (e->>'id') e->>'id', p_family, e, (e->>'upd')::bigint
    from jsonb_array_elements(v_prices) as e
   where jsonb_typeof(e) = 'object' and e ? 'id' and e ? 'upd' and length(e::text) <= 4000
   order by e->>'id', (e->>'upd')::bigint desc
  on conflict (id) do update
     set data = excluded.data,
         updated_at = excluded.updated_at,
         changed_at = clock_timestamp()
   where t.family_id = excluded.family_id and t.updated_at < excluded.updated_at;
  get diagnostics n = row_count;

  -- Gelöschte Preise nach 60 Tagen endgültig entfernen.
  delete from public.sk_prices p
   where p.family_id = p_family
     and coalesce((p.data->>'del')::boolean, false)
     and p.changed_at < now() - interval '60 days';

  return json_build_object('prices', n);
end
$$;

-- Alle eigenen Preise, die sich seit p_since geändert haben (p_since leer = alle).
create or replace function public.sk_pull_prices(p_family uuid, p_since timestamptz default null)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_now   timestamptz := clock_timestamp();
  v_since timestamptz := coalesce(p_since, '-infinity'::timestamptz);
begin
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  return json_build_object(
    'now', v_now,
    'prices', coalesce((select json_agg(p.data order by p.changed_at)
                          from public.sk_prices p
                         where p.family_id = p_family and p.changed_at > v_since), '[]'::json)
  );
end
$$;

-- ------------------------------------------------------------------ Wachhalten
-- Siehe wachhalten.sql: hält ein kostenloses Projekt aktiv (GitHub-Workflow).

create table if not exists public.sk_keepalive (
  id       int primary key default 1 check (id = 1),
  last_at  timestamptz not null default now(),
  pings    bigint not null default 0
);
alter table public.sk_keepalive enable row level security;
revoke all on public.sk_keepalive from public, anon, authenticated;

create or replace function public.sk_ping()
returns json
language sql
security definer
set search_path = ''
as $$
  insert into public.sk_keepalive as k (id, last_at, pings)
  values (1, now(), 1)
  on conflict (id) do update set last_at = now(), pings = k.pings + 1
  returning json_build_object('ok', true, 'at', last_at, 'pings', pings);
$$;

revoke all on function public.sk_ping() from public;
grant execute on function public.sk_ping() to anon, authenticated;


-- ------------------------------------------------------------------ Rechte

revoke all on function public.sk_new_code()                     from public, anon, authenticated;
revoke all on function public.sk_is_member(uuid)                from public, anon, authenticated;
revoke all on function public.sk_clean_name(text)               from public, anon, authenticated;
revoke all on function public.sk_create_family(text, text)      from public, anon;
revoke all on function public.sk_join_family(text, text, boolean) from public, anon;
revoke all on function public.sk_remove_member(uuid, uuid)      from public, anon;
revoke all on function public.sk_take_over_member(uuid, uuid)   from public, anon;
revoke all on function public.sk_rename_family(uuid, text)      from public, anon;
revoke all on function public.sk_new_join_code(uuid)            from public, anon;
revoke all on function public.sk_rename_member(uuid, text)      from public, anon;
revoke all on function public.sk_leave_family(uuid)             from public, anon;
revoke all on function public.sk_push(uuid, jsonb, jsonb)       from public, anon;
revoke all on function public.sk_pull(uuid, timestamptz)        from public, anon;
revoke all on function public.sk_push_prices(uuid, jsonb)       from public, anon;
revoke all on function public.sk_pull_prices(uuid, timestamptz) from public, anon;

grant execute on function public.sk_create_family(text, text)   to authenticated;
grant execute on function public.sk_join_family(text, text, boolean) to authenticated;
grant execute on function public.sk_remove_member(uuid, uuid)   to authenticated;
grant execute on function public.sk_take_over_member(uuid, uuid) to authenticated;
grant execute on function public.sk_rename_family(uuid, text)   to authenticated;
grant execute on function public.sk_new_join_code(uuid)         to authenticated;
grant execute on function public.sk_rename_member(uuid, text)   to authenticated;
grant execute on function public.sk_leave_family(uuid)          to authenticated;
grant execute on function public.sk_push(uuid, jsonb, jsonb)    to authenticated;
grant execute on function public.sk_pull(uuid, timestamptz)     to authenticated;
grant execute on function public.sk_push_prices(uuid, jsonb)    to authenticated;
grant execute on function public.sk_pull_prices(uuid, timestamptz) to authenticated;

notify pgrst, 'reload schema';

-- ---------------------------------------------------------------------------
-- Web-Version (0.6): Ist der angemeldete Nutzer Mitglied irgendeiner Familie?
-- Die Edge Function „proxy“ lässt nur Mitglieder durch.
create or replace function public.sk_am_member()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.sk_members m where m.user_id = auth.uid());
$$;

revoke all on function public.sk_am_member() from public, anon;
grant execute on function public.sk_am_member() to authenticated;
