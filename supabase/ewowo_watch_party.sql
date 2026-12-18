-- ============================================================================
-- ewowo: samen kijken (watch party) voor Supabase
--
-- Nuvio's self-host-pakket bevat de serverkant van "Party" niet. Dit bestand
-- voegt die toe, passend bij wat de app verwacht (core/party/PartyApi.kt,
-- PartyChannel.kt en PartyRepository.kt):
--   * RPC's watch_party_create / join / preview / heartbeat / update / leave /
--     end / set_host_only / remove_member / clock / enabled
--   * een privé realtime-kanaal per party ("watch-party:<id>") waar alleen
--     leden berichten op mogen ontvangen en versturen
--   * serverberichten op dat kanaal: member_joined, member_left, media,
--     control en ended
--
-- Uitvoeren: Supabase-dashboard > SQL Editor > dit hele bestand plakken > Run.
-- Opnieuw uitvoeren mag; alles gebruikt "if not exists" / "or replace".
-- ============================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------- tabellen --

create table if not exists public.watch_parties (
    id              uuid primary key default gen_random_uuid(),
    code            text not null,
    created_by      uuid not null references auth.users (id) on delete cascade,
    host_member_id  uuid,
    host_only       boolean not null default false,
    media           jsonb not null,
    playback        jsonb,
    max_members     integer not null default 8,   -- Nuvio gebruikt 3; voor familie wat ruimer
    created_at      timestamptz not null default now(),
    updated_at      timestamptz not null default now(),
    ended_at        timestamptz,
    ended_reason    text
);

-- Een code is uniek zolang de party loopt; na afloop mag hij opnieuw gebruikt worden.
create unique index if not exists watch_parties_active_code
    on public.watch_parties (code) where ended_at is null;

create table if not exists public.watch_party_members (
    id             uuid primary key default gen_random_uuid(),
    party_id       uuid not null references public.watch_parties (id) on delete cascade,
    user_id        uuid not null references auth.users (id) on delete cascade,
    device_id      text not null,
    profile_index  integer,
    display_name   text not null,
    avatar_url     text,
    avatar_color   text,
    joined_at      timestamptz not null default now(),
    last_seen_at   timestamptz not null default now(),
    left_at        timestamptz,
    removed        boolean not null default false
);

create index if not exists watch_party_members_party on public.watch_party_members (party_id) where left_at is null;
create index if not exists watch_party_members_user on public.watch_party_members (user_id, device_id) where left_at is null;

-- Alleen bereikbaar via de functies hieronder (security definer), nooit direct.
alter table public.watch_parties enable row level security;
alter table public.watch_party_members enable row level security;
revoke all on public.watch_parties from anon, authenticated;
revoke all on public.watch_party_members from anon, authenticated;

-- ---------------------------------------------------------------- hulpjes ---

create or replace function public._wp_now_ms()
returns bigint language sql volatile as $$
    select (extract(epoch from clock_timestamp()) * 1000)::bigint
$$;

create or replace function public._wp_topic(p_party_id uuid)
returns text language sql immutable as $$
    select 'watch-party:' || p_party_id::text
$$;

-- Bericht naar iedereen in de party (privé realtime-kanaal).
create or replace function public._wp_broadcast(p_party_id uuid, p_event text, p_payload jsonb)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
    perform realtime.send(p_payload, p_event, public._wp_topic(p_party_id), true);
exception when others then
    -- Realtime is "nice to have" voor dit bericht; de app haalt de stand ook op via heartbeat.
    raise warning 'watch party broadcast % mislukt: %', p_event, sqlerrm;
end $$;

create or replace function public._wp_member_json(m public.watch_party_members)
returns jsonb language sql immutable as $$
    select jsonb_strip_nulls(jsonb_build_object(
        'id', m.id,
        'display_name', m.display_name,
        'avatar_url', m.avatar_url,
        'avatar_color', m.avatar_color
    ))
$$;

create or replace function public._wp_snapshot(p_party_id uuid, p_member_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
begin
    select * into p from public.watch_parties where id = p_party_id;
    if not found then
        return jsonb_build_object('error', 'party_not_found');
    end if;
    if p.ended_at is not null then
        return jsonb_build_object('error', 'party_ended');
    end if;
    return jsonb_build_object(
        'party', jsonb_strip_nulls(jsonb_build_object(
            'id', p.id,
            'code', p.code,
            'host_member_id', p.host_member_id,
            'host_only', p.host_only,
            'media', p.media,
            'playback', p.playback,
            'max_members', p.max_members
        )),
        'members', coalesce((
            select jsonb_agg(public._wp_member_json(m) order by m.joined_at)
            from public.watch_party_members m
            where m.party_id = p.id and m.left_at is null
        ), '[]'::jsonb),
        'member_id', p_member_id,
        'server_time_ms', public._wp_now_ms()
    );
end $$;

-- Party beëindigen en iedereen laten weten waarom.
create or replace function public._wp_end(p_party_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
    update public.watch_parties
       set ended_at = now(), ended_reason = p_reason, updated_at = now()
     where id = p_party_id and ended_at is null;
    update public.watch_party_members
       set left_at = now()
     where party_id = p_party_id and left_at is null;
    perform public._wp_broadcast(p_party_id, 'ended', jsonb_build_object('reason', p_reason));
end $$;

-- Lid laat de party los (vrijwillig, verwijderd of verlopen) en geef zo nodig
-- de host-rol door aan het langst aanwezige lid. Leeg = party voorbij.
create or replace function public._wp_drop_member(p_member_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
    m public.watch_party_members;
    p public.watch_parties;
    next_host uuid;
begin
    update public.watch_party_members
       set left_at = now(), removed = (p_reason = 'removed')
     where id = p_member_id and left_at is null
    returning * into m;
    if not found then return; end if;

    select * into p from public.watch_parties where id = m.party_id for update;
    if p.ended_at is not null then return; end if;

    next_host := p.host_member_id;
    if p.host_member_id = m.id then
        select id into next_host
          from public.watch_party_members
         where party_id = p.id and left_at is null
         order by joined_at
         limit 1;
        if next_host is null then
            perform public._wp_end(p.id, 'empty');
            return;
        end if;
        update public.watch_parties set host_member_id = next_host, updated_at = now() where id = p.id;
    elsif not exists (select 1 from public.watch_party_members where party_id = p.id and left_at is null) then
        perform public._wp_end(p.id, 'empty');
        return;
    end if;

    perform public._wp_broadcast(p.id, 'member_left', jsonb_build_object(
        'member_id', m.id, 'reason', p_reason, 'host_member_id', next_host));
end $$;

-- Leden die al een tijd geen heartbeat stuurden (app: elke 2 minuten) opruimen.
create or replace function public._wp_cleanup(p_party_id uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
    stale uuid;
begin
    for stale in
        select id from public.watch_party_members
         where party_id = p_party_id and left_at is null
           and last_seen_at < now() - interval '6 minutes'
    loop
        perform public._wp_drop_member(stale, 'timeout');
    end loop;
end $$;

-- Het actieve lid voor deze gebruiker + dit apparaat.
create or replace function public._wp_current_member(p_party_id uuid, p_device_id text)
returns public.watch_party_members language sql stable security definer set search_path = public, pg_temp as $$
    select * from public.watch_party_members
     where party_id = p_party_id and user_id = auth.uid() and device_id = p_device_id and left_at is null
     order by joined_at desc
     limit 1
$$;

create or replace function public._wp_new_code()
returns text language plpgsql volatile as $$
declare
    alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';  -- = PARTY_CODE_ALPHABET in de app
    candidate text;
    i int;
begin
    loop
        candidate := '';
        for i in 1..6 loop
            candidate := candidate || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1);
        end loop;
        exit when not exists (select 1 from public.watch_parties where code = candidate and ended_at is null);
    end loop;
    return candidate;
end $$;

create or replace function public._wp_clean_text(p_value text, p_max int)
returns text language sql immutable as $$
    select nullif(left(btrim(coalesce(p_value, '')), p_max), '')
$$;

-- ------------------------------------------------------------- RPC's (app) --

create or replace function public.watch_party_enabled()
returns boolean language sql stable as $$ select true $$;

create or replace function public.watch_party_clock()
returns bigint language sql volatile as $$ select public._wp_now_ms() $$;

create or replace function public.watch_party_create(
    p_device_id text,
    p_display_name text,
    p_avatar_url text,
    p_avatar_color text,
    p_media jsonb,
    p_playback jsonb default null,
    p_profile_index integer default null
) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    uid uuid := auth.uid();
    new_party public.watch_parties;
    member_id uuid;
    old_member uuid;
begin
    if uid is null then return jsonb_build_object('error', 'unauthorized'); end if;
    if p_media is null or jsonb_typeof(p_media) <> 'object' then
        return jsonb_build_object('error', 'invalid_media');
    end if;
    if (select count(*) from public.watch_parties
         where created_by = uid and created_at > now() - interval '10 minutes') >= 10 then
        return jsonb_build_object('error', 'rate_limited');
    end if;

    -- Dit apparaat zit maar in één party tegelijk.
    for old_member in
        select id from public.watch_party_members
         where user_id = uid and device_id = p_device_id and left_at is null
    loop
        perform public._wp_drop_member(old_member, 'left');
    end loop;

    insert into public.watch_parties (code, created_by, media, playback)
    values (public._wp_new_code(), uid, p_media, p_playback)
    returning * into new_party;

    insert into public.watch_party_members (party_id, user_id, device_id, profile_index, display_name, avatar_url, avatar_color)
    values (new_party.id, uid, p_device_id, p_profile_index,
            coalesce(public._wp_clean_text(p_display_name, 40), 'ewowo'),
            public._wp_clean_text(p_avatar_url, 512),
            public._wp_clean_text(p_avatar_color, 7))
    returning id into member_id;

    update public.watch_parties set host_member_id = member_id where id = new_party.id;
    return public._wp_snapshot(new_party.id, member_id);
end $$;

create or replace function public.watch_party_join(
    p_code text,
    p_device_id text,
    p_display_name text,
    p_avatar_url text,
    p_avatar_color text,
    p_profile_index integer default null
) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    uid uuid := auth.uid();
    p public.watch_parties;
    existing public.watch_party_members;
    member_id uuid;
    old_member uuid;
begin
    if uid is null then return jsonb_build_object('error', 'unauthorized'); end if;

    select * into p from public.watch_parties
     where code = upper(btrim(p_code)) and ended_at is null
     for update;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;

    perform public._wp_cleanup(p.id);
    select * into p from public.watch_parties where id = p.id;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;

    if exists (select 1 from public.watch_party_members
                where party_id = p.id and user_id = uid and device_id = p_device_id and removed) then
        return jsonb_build_object('error', 'removed');
    end if;

    -- Opnieuw verbinden vanaf hetzelfde apparaat: zelfde lid houden.
    select * into existing from public._wp_current_member(p.id, p_device_id);
    if existing.id is not null then
        update public.watch_party_members
           set last_seen_at = now(),
               display_name = coalesce(public._wp_clean_text(p_display_name, 40), display_name),
               avatar_url = public._wp_clean_text(p_avatar_url, 512),
               avatar_color = public._wp_clean_text(p_avatar_color, 7),
               profile_index = coalesce(p_profile_index, profile_index)
         where id = existing.id;
        return public._wp_snapshot(p.id, existing.id);
    end if;

    if (select count(*) from public.watch_party_members where party_id = p.id and left_at is null) >= p.max_members then
        return jsonb_build_object('error', 'party_full');
    end if;

    for old_member in
        select id from public.watch_party_members
         where user_id = uid and device_id = p_device_id and left_at is null
    loop
        perform public._wp_drop_member(old_member, 'left');
    end loop;

    insert into public.watch_party_members (party_id, user_id, device_id, profile_index, display_name, avatar_url, avatar_color)
    values (p.id, uid, p_device_id, p_profile_index,
            coalesce(public._wp_clean_text(p_display_name, 40), 'ewowo'),
            public._wp_clean_text(p_avatar_url, 512),
            public._wp_clean_text(p_avatar_color, 7))
    returning id into member_id;

    perform public._wp_broadcast(p.id, 'member_joined', jsonb_build_object('member_id', member_id));
    return public._wp_snapshot(p.id, member_id);
end $$;

create or replace function public.watch_party_preview(p_code text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    host public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where code = upper(btrim(p_code)) and ended_at is null;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    perform public._wp_cleanup(p.id);
    select * into p from public.watch_parties where id = p.id;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_not_found'); end if;
    select * into host from public.watch_party_members where id = p.host_member_id;
    return jsonb_strip_nulls(jsonb_build_object(
        'media', p.media,
        'host', case when host.id is null then null else public._wp_member_json(host) end,
        'members', (select count(*) from public.watch_party_members where party_id = p.id and left_at is null),
        'max_members', p.max_members
    ));
end $$;

create or replace function public.watch_party_heartbeat(p_party_id uuid, p_device_id text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;

    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;

    update public.watch_party_members set last_seen_at = now() where id = me.id;
    perform public._wp_cleanup(p_party_id);
    return public._wp_snapshot(p_party_id, me.id);
end $$;

create or replace function public.watch_party_update(
    p_party_id uuid,
    p_device_id text,
    p_media jsonb default null,
    p_playback jsonb default null
) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
    is_host boolean;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id for update;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;

    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    is_host := (p.host_member_id = me.id);

    update public.watch_party_members set last_seen_at = now() where id = me.id;

    -- Alleen de host kiest wat er gekeken wordt.
    if p_media is not null and is_host and jsonb_typeof(p_media) = 'object' then
        update public.watch_parties
           set media = p_media, playback = coalesce(p_playback, playback), updated_at = now()
         where id = p.id;
        perform public._wp_broadcast(p.id, 'media', jsonb_build_object('media', p_media, 'playback', p_playback));
    elsif p_playback is not null and (is_host or not p.host_only) then
        -- Afspeelstand bewaren voor wie later instapt; live sync gaat via het realtime-kanaal.
        update public.watch_parties set playback = p_playback, updated_at = now() where id = p.id;
    end if;

    return public._wp_snapshot(p.id, me.id);
end $$;

create or replace function public.watch_party_leave(p_party_id uuid, p_device_id text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is not null then
        perform public._wp_drop_member(me.id, 'left');
    end if;
    return jsonb_build_object('ok', true);
end $$;

create or replace function public.watch_party_end(p_party_id uuid, p_device_id text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id for update;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('ok', true); end if;
    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    if p.host_member_id <> me.id then return jsonb_build_object('error', 'not_host'); end if;
    perform public._wp_end(p.id, 'host');
    return jsonb_build_object('ok', true);
end $$;

create or replace function public.watch_party_set_host_only(p_party_id uuid, p_device_id text, p_host_only boolean)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id for update;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;
    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    if p.host_member_id <> me.id then return jsonb_build_object('error', 'not_host'); end if;

    if p.host_only <> p_host_only then
        update public.watch_parties set host_only = p_host_only, updated_at = now() where id = p.id;
        perform public._wp_broadcast(p.id, 'control', jsonb_build_object('host_only', p_host_only));
    end if;
    return public._wp_snapshot(p.id, me.id);
end $$;

create or replace function public.watch_party_remove_member(p_party_id uuid, p_device_id text, p_member_id uuid)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;
    select * into me from public._wp_current_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    if p.host_member_id <> me.id then return jsonb_build_object('error', 'not_host'); end if;
    if p_member_id <> me.id and exists (
        select 1 from public.watch_party_members where id = p_member_id and party_id = p.id and left_at is null
    ) then
        perform public._wp_drop_member(p_member_id, 'removed');
    end if;
    return public._wp_snapshot(p.id, me.id);
end $$;

-- ----------------------------------------------------------- rechten --------

revoke all on function public._wp_now_ms() from public, anon, authenticated;
revoke all on function public._wp_topic(uuid) from public, anon, authenticated;
revoke all on function public._wp_broadcast(uuid, text, jsonb) from public, anon, authenticated;
revoke all on function public._wp_member_json(public.watch_party_members) from public, anon, authenticated;
revoke all on function public._wp_snapshot(uuid, uuid) from public, anon, authenticated;
revoke all on function public._wp_end(uuid, text) from public, anon, authenticated;
revoke all on function public._wp_drop_member(uuid, text) from public, anon, authenticated;
revoke all on function public._wp_cleanup(uuid) from public, anon, authenticated;
revoke all on function public._wp_current_member(uuid, text) from public, anon, authenticated;
revoke all on function public._wp_new_code() from public, anon, authenticated;
revoke all on function public._wp_clean_text(text, int) from public, anon, authenticated;

revoke all on function public.watch_party_create(text, text, text, text, jsonb, jsonb, integer) from public, anon;
revoke all on function public.watch_party_join(text, text, text, text, text, integer) from public, anon;
revoke all on function public.watch_party_preview(text) from public, anon;
revoke all on function public.watch_party_heartbeat(uuid, text) from public, anon;
revoke all on function public.watch_party_update(uuid, text, jsonb, jsonb) from public, anon;
revoke all on function public.watch_party_leave(uuid, text) from public, anon;
revoke all on function public.watch_party_end(uuid, text) from public, anon;
revoke all on function public.watch_party_set_host_only(uuid, text, boolean) from public, anon;
revoke all on function public.watch_party_remove_member(uuid, text, uuid) from public, anon;

grant execute on function public.watch_party_create(text, text, text, text, jsonb, jsonb, integer) to authenticated;
grant execute on function public.watch_party_join(text, text, text, text, text, integer) to authenticated;
grant execute on function public.watch_party_preview(text) to authenticated;
grant execute on function public.watch_party_heartbeat(uuid, text) to authenticated;
grant execute on function public.watch_party_update(uuid, text, jsonb, jsonb) to authenticated;
grant execute on function public.watch_party_leave(uuid, text) to authenticated;
grant execute on function public.watch_party_end(uuid, text) to authenticated;
grant execute on function public.watch_party_set_host_only(uuid, text, boolean) to authenticated;
grant execute on function public.watch_party_remove_member(uuid, text, uuid) to authenticated;
grant execute on function public.watch_party_enabled() to anon, authenticated;
grant execute on function public.watch_party_clock() to anon, authenticated;
-- _wp_now_ms wordt door watch_party_clock aangeroepen (geen security definer), dus die mag wel
grant execute on function public._wp_now_ms() to anon, authenticated;

-- ------------------------------------------- privé realtime-kanaal ----------
-- Alleen actieve leden van de party mogen op "watch-party:<id>" luisteren
-- (select) en berichten/presence versturen (insert).

create or replace function public._wp_can_use_topic(p_topic text)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
    select p_topic like 'watch-party:%'
       and exists (
           select 1
             from public.watch_party_members m
             join public.watch_parties p on p.id = m.party_id
            where m.party_id::text = substring(p_topic from 13)
              and m.user_id = auth.uid()
              and m.left_at is null
              and p.ended_at is null
       )
$$;
revoke all on function public._wp_can_use_topic(text) from public, anon;
grant execute on function public._wp_can_use_topic(text) to authenticated;

drop policy if exists "ewowo watch party: leden ontvangen" on realtime.messages;
create policy "ewowo watch party: leden ontvangen"
    on realtime.messages for select to authenticated
    using (public._wp_can_use_topic(realtime.topic()));

drop policy if exists "ewowo watch party: leden versturen" on realtime.messages;
create policy "ewowo watch party: leden versturen"
    on realtime.messages for insert to authenticated
    with check (public._wp_can_use_topic(realtime.topic()));

-- PostgREST de nieuwe functies laten zien
notify pgrst, 'reload schema';
