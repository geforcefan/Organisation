-- ============================================================
-- Kind-Orga: Datenbank-Einrichtung (Supabase)
-- Komplett in den SQL Editor einfügen und "Run" drücken.
-- Das Skript kann gefahrlos mehrfach ausgeführt werden.
-- ============================================================

-- Erweiterungen: pg_net verschickt Nachrichten, http liest Telegram aus
create extension if not exists pg_net;
do $$
begin
  create extension if not exists http with schema extensions;
exception when others then
  raise notice 'Erweiterung "http" nicht verfügbar. Telegram lässt sich dann nur über die Chat-ID verbinden.';
end $$;

-- ------------------------------------------------------------
-- Tabellen
-- ------------------------------------------------------------

-- Die zwei Personen, die Zugriff haben
create table if not exists public.members (
  email            text primary key,
  name             text not null unique,
  telegram_chat_id bigint,
  link_code        text,
  is_admin         boolean not null default false
);
alter table public.members add column if not exists is_admin boolean not null default false;

-- Geheime Einstellungen (Bot-Token usw.). Von außen nicht lesbar.
create table if not exists public.app_secrets (
  key   text primary key,
  value text not null default ''
);

insert into public.app_secrets (key, value) values
  ('telegram_bot_token', ''),
  ('telegram_bot_username', ''),
  ('app_url', ''),
  ('resend_api_key', ''),
  ('mail_from', '')
on conflict (key) do nothing;

-- Die Anfragen
create table if not exists public.requests (
  id            uuid primary key default gen_random_uuid(),
  created_at    timestamptz not null default now(),
  created_by    text not null,
  kind          text not null check (kind in ('abholen', 'ins_bett')),
  start_date    date not null,
  start_time    time not null,
  overnight     boolean not null default false,
  handover      text check (handover in ('ich_hole', 'bitte_bringen')),
  end_date      date,
  end_time      time,
  return_mode   text check (return_mode in ('ich_bringe', 'bitte_holen')),
  note          text not null default '' check (char_length(note) <= 500),
  status        text not null default 'offen'
                check (status in ('offen', 'angenommen', 'abgelehnt', 'zurueckgezogen')),
  responded_by  text,
  responded_at  timestamptz,
  response_note text not null default '' check (char_length(response_note) <= 500)
);

create index if not exists requests_start_idx on public.requests (start_date, start_time);

-- ------------------------------------------------------------
-- Zugriffsschutz
-- ------------------------------------------------------------

alter table public.members     enable row level security;
alter table public.app_secrets enable row level security;
alter table public.requests    enable row level security;

revoke all on public.members, public.app_secrets, public.requests from anon, authenticated;
grant select, insert on public.requests to authenticated;

-- Wer ist gerade angemeldet? Gibt den Namen zurück oder nichts.
create or replace function public.current_member_name()
returns text
language sql stable security definer set search_path = public
as $$
  select name from public.members
  where lower(email) = lower(auth.jwt() ->> 'email')
  limit 1
$$;

drop policy if exists "Mitglieder lesen" on public.requests;
create policy "Mitglieder lesen" on public.requests
  for select to authenticated
  using (public.current_member_name() is not null);

drop policy if exists "Mitglieder anfragen" on public.requests;
create policy "Mitglieder anfragen" on public.requests
  for insert to authenticated
  with check (public.current_member_name() is not null);

-- Registrieren darf sich nur, wer in "members" steht.
create or replace function public.only_members_may_register()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if not exists (select 1 from public.members where lower(email) = lower(new.email)) then
    raise exception 'Diese E-Mail ist nicht freigeschaltet';
  end if;
  return new;
end $$;

do $$
begin
  drop trigger if exists only_members_may_register on auth.users;
  create trigger only_members_may_register
    before insert on auth.users
    for each row execute function public.only_members_may_register();
exception when others then
  raise notice 'Registrierungs-Sperre konnte nicht angelegt werden: %', sqlerrm;
end $$;

-- Ändern und Löschen ist direkt nicht möglich, nur über die Funktionen unten.
-- So bleibt jede Anfrage mit ihrer Antwort nachvollziehbar.

-- ------------------------------------------------------------
-- Anfrage prüfen, bevor sie gespeichert wird
-- ------------------------------------------------------------

create or replace function public.requests_before_insert()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  me    text := public.current_member_name();
  today date := (now() at time zone 'Europe/Berlin')::date;
begin
  if me is null then
    raise exception 'Kein Zugriff';
  end if;

  new.id            := gen_random_uuid();
  new.created_at    := now();
  new.created_by    := me;
  new.status        := 'offen';
  new.responded_by  := null;
  new.responded_at  := null;
  new.response_note := '';
  new.note          := btrim(coalesce(new.note, ''));
  new.overnight     := coalesce(new.overnight, false);

  if new.start_date < today then
    raise exception 'Das Datum liegt in der Vergangenheit';
  end if;

  if new.kind = 'ins_bett' and not new.overnight then
    -- Nur vorbeikommen: keine Übergabe, keine Rückgabe
    new.handover    := null;
    new.return_mode := null;
    new.end_date    := null;
    new.end_time    := null;
  else
    if new.handover is null or new.return_mode is null or new.end_time is null then
      raise exception 'Bitte Übergabe und Rückgabe vollständig angeben';
    end if;
    if not new.overnight then
      new.end_date := new.start_date;
    end if;
    if new.end_date is null then
      raise exception 'Bitte das Datum der Rückgabe angeben';
    end if;
    if new.overnight and new.end_date <= new.start_date then
      raise exception 'Bei Übernachtung muss die Rückgabe an einem späteren Tag sein';
    end if;
    if (new.end_date + new.end_time) <= (new.start_date + new.start_time) then
      raise exception 'Die Rückgabe muss nach dem Beginn liegen';
    end if;
  end if;

  return new;
end $$;

drop trigger if exists requests_before_insert on public.requests;
create trigger requests_before_insert
  before insert on public.requests
  for each row execute function public.requests_before_insert();

-- ------------------------------------------------------------
-- Antworten und Zurückziehen
-- ------------------------------------------------------------

create or replace function public.respond_request(p_id uuid, p_decision text, p_note text default '')
returns void
language plpgsql security definer set search_path = public
as $$
declare
  me text := public.current_member_name();
  r  public.requests;
begin
  if me is null then
    raise exception 'Kein Zugriff';
  end if;
  if p_decision not in ('angenommen', 'abgelehnt') then
    raise exception 'Ungültige Antwort';
  end if;

  select * into r from public.requests where id = p_id for update;
  if not found then
    raise exception 'Anfrage nicht gefunden';
  end if;
  if r.created_by = me then
    raise exception 'Die eigene Anfrage kann nur die andere Person beantworten';
  end if;
  if r.status <> 'offen' then
    raise exception 'Diese Anfrage ist schon beantwortet';
  end if;

  update public.requests
     set status        = p_decision,
         responded_by  = me,
         responded_at  = now(),
         response_note = left(btrim(coalesce(p_note, '')), 500)
   where id = p_id;
end $$;

create or replace function public.withdraw_request(p_id uuid)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  me text := public.current_member_name();
  r  public.requests;
begin
  if me is null then
    raise exception 'Kein Zugriff';
  end if;

  select * into r from public.requests where id = p_id for update;
  if not found then
    raise exception 'Anfrage nicht gefunden';
  end if;
  if r.created_by <> me then
    raise exception 'Nur die eigene Anfrage lässt sich zurückziehen';
  end if;
  if r.status not in ('offen', 'angenommen') then
    raise exception 'Diese Anfrage ist schon abgeschlossen';
  end if;

  update public.requests set status = 'zurueckgezogen' where id = p_id;
end $$;

-- ------------------------------------------------------------
-- Texte für die Benachrichtigungen
-- ------------------------------------------------------------

create or replace function public.fmt_day(d date)
returns text
language sql immutable
as $$
  select (array['Mo', 'Di', 'Mi', 'Do', 'Fr', 'Sa', 'So'])[extract(isodow from d)::int]
         || ', ' || to_char(d, 'DD.MM.YYYY')
$$;

create or replace function public.request_text(r public.requests)
returns text
language plpgsql stable security definer set search_path = public
as $$
declare
  other text;
  t     text;
begin
  select name into other from public.members
   where name <> r.created_by order by name limit 1;
  other := coalesce(other, 'die andere Person');

  t := case r.kind when 'abholen' then 'Abholen' else 'Ins Bett bringen' end
       || ': ' || public.fmt_day(r.start_date)
       || ', ' || to_char(r.start_time, 'HH24:MI') || ' Uhr';

  if r.overnight then
    t := t || E'\nMit Übernachtung';
  end if;

  if r.handover is not null then
    t := t || E'\nÜbergabe: '
           || case r.handover
                when 'ich_hole' then r.created_by || ' holt ab'
                else other || ' bringt das Kind'
              end;
  end if;

  if r.end_date is not null then
    t := t || E'\nRückgabe: ' || public.fmt_day(r.end_date)
           || ', ' || to_char(r.end_time, 'HH24:MI') || ' Uhr'
           || case r.return_mode
                when 'ich_bringe'  then ', ' || r.created_by || ' bringt zurück'
                when 'bitte_holen' then ', ' || other || ' holt ab'
                else ''
              end;
  end if;

  if r.note <> '' then
    t := t || E'\nNotiz: ' || r.note;
  end if;

  return t;
end $$;

-- ------------------------------------------------------------
-- Benachrichtigung an beide: Telegram, auf Wunsch auch E-Mail
-- ------------------------------------------------------------

create or replace function public.notify_request()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  v_token  text;
  v_url    text;
  v_resend text;
  v_from   text;
  v_head   text;
  v_msg    text;
  m        record;
begin
  if tg_op = 'UPDATE' and new.status = old.status then
    return new;
  end if;

  if tg_op = 'INSERT' then
    v_head := 'Neue Anfrage von ' || new.created_by;
  elsif new.status = 'angenommen' then
    v_head := new.responded_by || ' hat die Anfrage von ' || new.created_by || ' angenommen';
  elsif new.status = 'abgelehnt' then
    v_head := new.responded_by || ' hat die Anfrage von ' || new.created_by || ' abgelehnt';
  elsif new.status = 'zurueckgezogen' then
    v_head := new.created_by || ' hat die Anfrage zurückgezogen';
  else
    return new;
  end if;

  -- Eine fehlgeschlagene Benachrichtigung darf das Speichern nie verhindern
  begin
    v_msg := v_head || E'\n\n' || public.request_text(new);
    if new.response_note <> '' and new.status in ('angenommen', 'abgelehnt') then
      v_msg := v_msg || E'\nAntwort: ' || new.response_note;
    end if;

    select value into v_token  from public.app_secrets where key = 'telegram_bot_token';
    select value into v_url    from public.app_secrets where key = 'app_url';
    select value into v_resend from public.app_secrets where key = 'resend_api_key';
    select value into v_from   from public.app_secrets where key = 'mail_from';

    if coalesce(v_url, '') <> '' then
      v_msg := v_msg || E'\n\n' || v_url;
    end if;

    if coalesce(v_token, '') <> '' then
      for m in select telegram_chat_id from public.members where telegram_chat_id is not null loop
        perform net.http_post(
          url     := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
          body    := jsonb_build_object('chat_id', m.telegram_chat_id, 'text', v_msg),
          headers := '{"Content-Type": "application/json"}'::jsonb,
          timeout_milliseconds := 5000
        );
      end loop;
    end if;

    if coalesce(v_resend, '') <> '' and coalesce(v_from, '') <> '' then
      for m in select email from public.members loop
        perform net.http_post(
          url     := 'https://api.resend.com/emails',
          body    := jsonb_build_object(
                       'from', v_from,
                       'to', jsonb_build_array(m.email),
                       'subject', 'Kind-Orga: ' || v_head,
                       'text', v_msg),
          headers := jsonb_build_object(
                       'Content-Type', 'application/json',
                       'Authorization', 'Bearer ' || v_resend),
          timeout_milliseconds := 5000
        );
      end loop;
    end if;
  exception when others then
    raise warning 'Benachrichtigung fehlgeschlagen: %', sqlerrm;
  end;

  return new;
end $$;

drop trigger if exists requests_notify on public.requests;
create trigger requests_notify
  after insert or update of status on public.requests
  for each row execute function public.notify_request();

-- ------------------------------------------------------------
-- Anmeldung und Telegram-Verbindung
-- ------------------------------------------------------------

create or replace function public.whoami()
returns json
language sql stable security definer set search_path = public
as $$
  select json_build_object(
           'name', m.name,
           'other', (select o.name from public.members o
                      where o.name <> m.name order by o.name limit 1),
           'telegram', m.telegram_chat_id is not null,
           'admin', m.is_admin,
           'bot', (select ltrim(value, '@') from public.app_secrets where key = 'telegram_bot_username'),
           'bot_ready', coalesce((select value <> '' from public.app_secrets where key = 'telegram_bot_token'), false))
    from public.members m
   where lower(m.email) = lower(auth.jwt() ->> 'email')
   limit 1
$$;

-- Einrichtung durch den Admin: Bot-Token und Adresse der Seite speichern
create or replace function public.admin_set_bot(p_token text, p_username text default '', p_url text default '')
returns json
language plpgsql security definer set search_path = public
as $$
declare
  v_token   text := btrim(coalesce(p_token, ''));
  v_name    text := ltrim(btrim(coalesce(p_username, '')), '@');
  v_status  int;
  v_content text;
  v_checked boolean := false;
begin
  if not exists (select 1 from public.members
                  where lower(email) = lower(auth.jwt() ->> 'email') and is_admin) then
    raise exception 'Das darf nur der Admin';
  end if;
  if v_token !~ '^[0-9]{5,}:[A-Za-z0-9_-]{20,}$' then
    raise exception 'Das sieht nicht nach einem Bot-Token aus. Kopier ihn komplett aus der Nachricht vom BotFather.';
  end if;

  -- Token bei Telegram prüfen und den Namen des Bots holen
  begin
    select status, content into v_status, v_content
      from extensions.http_get('https://api.telegram.org/bot' || v_token || '/getMe');
    v_checked := true;
  exception when others then
    v_checked := false;
  end;

  if v_checked then
    if v_status <> 200 then
      raise exception 'Telegram kennt diesen Token nicht. Bitte noch einmal vom BotFather kopieren.';
    end if;
    v_name := coalesce(v_content::jsonb #>> '{result,username}', v_name);
  end if;

  update public.app_secrets set value = v_token where key = 'telegram_bot_token';
  update public.app_secrets set value = v_name  where key = 'telegram_bot_username';
  if btrim(coalesce(p_url, '')) ~ '^https://' then
    update public.app_secrets set value = btrim(p_url) where key = 'app_url';
  end if;

  return json_build_object('bot', v_name, 'checked', v_checked);
end $$;

-- Schritt 1: Code erzeugen, den man dem Bot schickt
create or replace function public.telegram_link_start()
returns json
language plpgsql security definer set search_path = public
as $$
declare
  v_mail text := lower(auth.jwt() ->> 'email');
  v_code text;
  v_bot  text;
begin
  if public.current_member_name() is null then
    raise exception 'Kein Zugriff';
  end if;

  v_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));
  update public.members set link_code = v_code where lower(email) = v_mail;
  select value into v_bot from public.app_secrets where key = 'telegram_bot_username';

  return json_build_object('code', v_code, 'bot', ltrim(coalesce(v_bot, ''), '@'));
end $$;

-- Schritt 2: nachsehen, ob der Code beim Bot angekommen ist
create or replace function public.telegram_link_check()
returns boolean
language plpgsql security definer set search_path = public
as $$
declare
  v_mail    text := lower(auth.jwt() ->> 'email');
  v_code    text;
  v_token   text;
  v_status  int;
  v_content text;
  v_upd     jsonb;
  v_chat    bigint;
begin
  if public.current_member_name() is null then
    raise exception 'Kein Zugriff';
  end if;

  select link_code into v_code from public.members where lower(email) = v_mail;
  if v_code is null then
    return false;
  end if;

  select value into v_token from public.app_secrets where key = 'telegram_bot_token';
  if coalesce(v_token, '') = '' then
    raise exception 'Der Telegram-Bot ist noch nicht eingetragen';
  end if;

  begin
    select status, content into v_status, v_content
      from extensions.http_get('https://api.telegram.org/bot' || v_token || '/getUpdates');
  exception when others then
    raise exception 'Telegram ist gerade nicht erreichbar. Trag sonst deine Chat-ID von Hand ein.';
  end;

  if v_status <> 200 then
    raise exception 'Telegram lehnt den Bot-Token ab (Status %)', v_status;
  end if;

  for v_upd in select * from jsonb_array_elements(v_content::jsonb -> 'result') loop
    if position(v_code in upper(coalesce(v_upd #>> '{message,text}', ''))) > 0 then
      v_chat := (v_upd #>> '{message,chat,id}')::bigint;
    end if;
  end loop;

  if v_chat is null then
    return false;
  end if;

  update public.members
     set telegram_chat_id = v_chat, link_code = null
   where lower(email) = v_mail;

  perform net.http_post(
    url     := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
    body    := jsonb_build_object('chat_id', v_chat,
                 'text', 'Verbunden. Ab jetzt bekommst du hier jede Anfrage und jede Antwort.'),
    headers := '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds := 5000
  );
  return true;
end $$;

-- Ausweg: Chat-ID von Hand eintragen
create or replace function public.telegram_set_chat(p_chat bigint)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if public.current_member_name() is null then
    raise exception 'Kein Zugriff';
  end if;
  update public.members
     set telegram_chat_id = p_chat, link_code = null
   where lower(email) = lower(auth.jwt() ->> 'email');
end $$;

create or replace function public.telegram_unlink()
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if public.current_member_name() is null then
    raise exception 'Kein Zugriff';
  end if;
  update public.members
     set telegram_chat_id = null, link_code = null
   where lower(email) = lower(auth.jwt() ->> 'email');
end $$;

-- Testnachricht an sich selbst
create or replace function public.telegram_test()
returns void
language plpgsql security definer set search_path = public
as $$
declare
  v_token text;
  v_chat  bigint;
begin
  if public.current_member_name() is null then
    raise exception 'Kein Zugriff';
  end if;

  select telegram_chat_id into v_chat from public.members
   where lower(email) = lower(auth.jwt() ->> 'email');
  if v_chat is null then
    raise exception 'Telegram ist noch nicht verbunden';
  end if;

  select value into v_token from public.app_secrets where key = 'telegram_bot_token';
  if coalesce(v_token, '') = '' then
    raise exception 'Der Telegram-Bot ist noch nicht eingetragen';
  end if;

  perform net.http_post(
    url     := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
    body    := jsonb_build_object('chat_id', v_chat, 'text', 'Testnachricht von Kind-Orga. Die Verbindung steht.'),
    headers := '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds := 5000
  );
end $$;

-- ------------------------------------------------------------
-- Wer darf welche Funktion aufrufen
-- ------------------------------------------------------------

revoke execute on function
  public.current_member_name(),
  public.requests_before_insert(),
  public.notify_request(),
  public.fmt_day(date),
  public.request_text(public.requests),
  public.respond_request(uuid, text, text),
  public.withdraw_request(uuid),
  public.whoami(),
  public.admin_set_bot(text, text, text),
  public.only_members_may_register(),
  public.telegram_link_start(),
  public.telegram_link_check(),
  public.telegram_set_chat(bigint),
  public.telegram_unlink(),
  public.telegram_test()
from public, anon, authenticated;

grant execute on function
  public.current_member_name(),
  public.respond_request(uuid, text, text),
  public.withdraw_request(uuid),
  public.whoami(),
  public.admin_set_bot(text, text, text),
  public.telegram_link_start(),
  public.telegram_link_check(),
  public.telegram_set_chat(bigint),
  public.telegram_unlink(),
  public.telegram_test()
to authenticated;
