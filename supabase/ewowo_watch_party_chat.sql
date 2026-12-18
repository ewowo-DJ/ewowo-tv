-- ============================================================================
-- ewowo: chat en "tweede scherm" voor samen kijken (nodig voor de Windows-versie)
--
-- Vult ewowo_watch_party.sql aan met:
--   * watch_party_send_message / watch_party_list_messages (groepschat)
--   * watch_party_link_profile (een tweede apparaat van hetzelfde profiel,
--     bv. je laptop naast de TV, koppelt aan jouw plek in de groep)
--
-- Uitvoeren NA ewowo_watch_party.sql. Opnieuw uitvoeren mag.
-- ============================================================================

create table if not exists public.watch_party_messages (
    id          bigint generated always as identity primary key,
    party_id    uuid not null references public.watch_parties (id) on delete cascade,
    member_id   uuid not null references public.watch_party_members (id) on delete cascade,
    body        text not null,
    client_id   text,
    sent_at     timestamptz not null default now()
);
create index if not exists watch_party_messages_party on public.watch_party_messages (party_id, id);
create unique index if not exists watch_party_messages_client on public.watch_party_messages (member_id, client_id) where client_id is not null;

alter table public.watch_party_messages enable row level security;
revoke all on public.watch_party_messages from anon, authenticated;

-- Het lid waarmee deze gebruiker praat: eerst het lid op dit apparaat,
-- anders (tweede scherm) het laatst actieve lid van deze gebruiker in de groep.
create or replace function public._wp_chat_member(p_party_id uuid, p_device_id text)
returns public.watch_party_members language sql stable security definer set search_path = public, pg_temp as $$
    select * from public.watch_party_members
     where party_id = p_party_id and user_id = auth.uid() and left_at is null
     order by (device_id = p_device_id) desc, last_seen_at desc
     limit 1
$$;

create or replace function public._wp_message_json(msg public.watch_party_messages, m public.watch_party_members, p_mine boolean)
returns jsonb language sql immutable as $$
    select jsonb_strip_nulls(jsonb_build_object(
        'id', msg.id,
        'member_id', msg.member_id,
        'name', m.display_name,
        'avatar_url', m.avatar_url,
        'avatar_color', m.avatar_color,
        'body', msg.body,
        'client_id', msg.client_id,
        'sent_at', (extract(epoch from msg.sent_at) * 1000)::bigint,
        'mine', p_mine
    ))
$$;

create or replace function public.watch_party_send_message(p_party_id uuid, p_device_id text, p_body text, p_client_id text default null)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    p public.watch_parties;
    me public.watch_party_members;
    msg public.watch_party_messages;
    clean text := left(btrim(coalesce(p_body, '')), 1000);
    client text := left(nullif(btrim(coalesce(p_client_id, '')), ''), 64);
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    select * into p from public.watch_parties where id = p_party_id;
    if not found then return jsonb_build_object('error', 'party_not_found'); end if;
    if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;
    select * into me from public._wp_chat_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;
    if clean = '' then return jsonb_build_object('error', 'empty'); end if;

    -- Zelfde bericht opnieuw verstuurd (bv. na een netwerkfout): niet dubbel opslaan.
    if client is not null then
        select * into msg from public.watch_party_messages where member_id = me.id and client_id = client;
        if found then
            return jsonb_build_object('message', public._wp_message_json(msg, me, true));
        end if;
    end if;

    if (select count(*) from public.watch_party_messages
         where member_id = me.id and sent_at > now() - interval '10 seconds') >= 10 then
        return jsonb_build_object('error', 'rate_limited');
    end if;

    insert into public.watch_party_messages (party_id, member_id, body, client_id)
    values (p.id, me.id, clean, client)
    returning * into msg;

    perform public._wp_broadcast(p.id, 'chat', public._wp_message_json(msg, me, false));
    return jsonb_build_object('message', public._wp_message_json(msg, me, true));
end $$;

create or replace function public.watch_party_list_messages(p_party_id uuid, p_device_id text, p_after bigint default null)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    me public.watch_party_members;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;
    if not exists (select 1 from public.watch_parties where id = p_party_id and ended_at is null) then
        return jsonb_build_object('error', 'party_ended');
    end if;
    select * into me from public._wp_chat_member(p_party_id, p_device_id);
    if me.id is null then return jsonb_build_object('error', 'not_member'); end if;

    return jsonb_build_object('messages', coalesce((
        select jsonb_agg(item order by item_id)
          from (
            select msg.id as item_id,
                   public._wp_message_json(msg, m, m.user_id = auth.uid()) as item
              from public.watch_party_messages msg
              join public.watch_party_members m on m.id = msg.member_id
             where msg.party_id = p_party_id
               and (p_after is null or msg.id > p_after)
             order by msg.id desc
             limit 100
          ) latest
    ), '[]'::jsonb));
end $$;

-- Tweede scherm: zoek de plek van dit profiel in een lopende groep (op een ander apparaat).
create or replace function public.watch_party_link_profile(p_device_id text, p_profile_index integer, p_member_id uuid default null)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
    seat public.watch_party_members;
    p public.watch_parties;
begin
    if auth.uid() is null then return jsonb_build_object('error', 'unauthorized'); end if;

    if p_member_id is not null then
        select * into seat from public.watch_party_members
         where id = p_member_id and user_id = auth.uid();
        if not found then return jsonb_build_object('error', 'not_member'); end if;
        select * into p from public.watch_parties where id = seat.party_id;
        if p.ended_at is not null then return jsonb_build_object('error', 'party_ended'); end if;
        if seat.left_at is not null then return jsonb_build_object('error', 'not_member'); end if;
    else
        select m.* into seat
          from public.watch_party_members m
          join public.watch_parties wp on wp.id = m.party_id
         where m.user_id = auth.uid()
           and m.profile_index = p_profile_index
           and m.device_id <> p_device_id
           and m.left_at is null
           and wp.ended_at is null
           and m.last_seen_at > now() - interval '6 minutes'
         order by m.last_seen_at desc
         limit 1;
        if seat.id is null then return jsonb_build_object('error', 'party_not_found'); end if;
    end if;

    return public._wp_snapshot(seat.party_id, seat.id);
end $$;

revoke all on function public._wp_chat_member(uuid, text) from public, anon, authenticated;
revoke all on function public._wp_message_json(public.watch_party_messages, public.watch_party_members, boolean) from public, anon, authenticated;
revoke all on function public.watch_party_send_message(uuid, text, text, text) from public, anon;
revoke all on function public.watch_party_list_messages(uuid, text, bigint) from public, anon;
revoke all on function public.watch_party_link_profile(text, integer, uuid) from public, anon;
grant execute on function public.watch_party_send_message(uuid, text, text, text) to authenticated;
grant execute on function public.watch_party_list_messages(uuid, text, bigint) to authenticated;
grant execute on function public.watch_party_link_profile(text, integer, uuid) to authenticated;

notify pgrst, 'reload schema';
