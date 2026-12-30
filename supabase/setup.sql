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

-- Die Anfragen.
-- kind: 'ins_bett' = Besuch dort, wo das Kind wohnt, auf Wunsch mit Übernachtung
--       'abholen'  = das Kind ist für eine bestimmte Zeit beim anderen Elternteil
-- hinweg / rueckweg: wer fährt, 'host' (dort wohnt das Kind) oder 'guest'
create table if not exists public.requests (
  id            uuid primary key default gen_random_uuid(),
  created_at    timestamptz not null default now(),
  created_by    text not null,
  kind          text not null check (kind in ('abholen', 'ins_bett')),
  start_date    date not null,
  start_time    time not null,
  overnight     boolean not null default false,
  end_date      date,
  end_time      time,
  note          text not null default '' check (char_length(note) <= 500),
  status        text not null default 'offen'
                check (status in ('offen', 'angenommen', 'abgelehnt', 'zurueckgezogen')),
  responded_by  text,
  responded_at  timestamptz,
  response_note text not null default '' check (char_length(response_note) <= 500)
);

-- Spalten, die seit der ersten Version dazugekommen sind
alter table public.requests add column if not exists hinweg        text;
alter table public.requests add column if not exists rueckweg      text;
alter table public.requests add column if not exists proposal      jsonb;
alter table public.requests add column if not exists proposed_by   text;
alter table public.requests add column if not exists proposed_at   timestamptz;
alter table public.requests add column if not exists proposal_note text not null default '';
alter table public.requests add column if not exists reminded_for  timestamptz;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'requests_hinweg_check') then
    alter table public.requests add constraint requests_hinweg_check
      check (hinweg in ('host', 'guest'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'requests_rueckweg_check') then
    alter table public.requests add constraint requests_rueckweg_check
      check (rueckweg in ('host', 'guest'));
  end if;
end $$;

create index if not exists requests_start_idx on public.requests (start_date, start_time);

-- Verlauf: jede Anfrage, Antwort und Änderung wird hier festgehalten
create table if not exists public.request_events (
  id         bigint generated always as identity primary key,
  request_id uuid not null references public.requests (id) on delete cascade,
  at         timestamptz not null default now(),
  actor      text not null,
  summary    text not null,
  details    text not null default ''
);
create index if not exists request_events_idx on public.request_events (request_id, at);

-- Übernahme aus der ersten Version (läuft nur, wenn es die alten Spalten noch gibt)
do $$
begin
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'requests' and column_name = 'handover') then
    insert into public.request_events (request_id, at, actor, summary, details)
    select r.id, r.created_at, r.created_by, 'Anfrage von ' || r.created_by, public.request_text(r)
      from public.requests r
     where not exists (select 1 from public.request_events e where e.request_id = r.id);

    insert into public.request_events (request_id, at, actor, summary)
    select r.id, r.responded_at, r.responded_by,
           r.responded_by || ' hat die Anfrage von ' || r.created_by || ' '
             || case r.status when 'abgelehnt' then 'abgelehnt' else 'angenommen' end
      from public.requests r
     where r.responded_at is not null
       and (select count(*) from public.request_events e where e.request_id = r.id) = 1;

    -- Übernachtet wird nur dort, wo das Kind wohnt
    update public.requests set kind = 'ins_bett' where kind = 'abholen' and overnight;
  end if;
end $$;

-- ------------------------------------------------------------
-- Zugriffsschutz
-- ------------------------------------------------------------

alter table public.members     enable row level security;
alter table public.app_secrets enable row level security;
alter table public.requests    enable row level security;
alter table public.request_events enable row level security;

revoke all on public.members, public.app_secrets, public.requests, public.request_events from anon, authenticated;
grant select, insert on public.requests to authenticated;
grant select on public.request_events to authenticated;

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

drop policy if exists "Mitglieder lesen Verlauf" on public.request_events;
create policy "Mitglieder lesen Verlauf" on public.request_events
  for select to authenticated
  using (public.current_member_name() is not null);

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
-- Wer ist wer
-- Das Kind wohnt bei der Person mit is_admin ("host").
-- Die andere Person ("guest") kommt zu Besuch oder nimmt das Kind zu sich.
-- hinweg / rueckweg sagen, wer von beiden fährt: 'host' oder 'guest'.
-- ------------------------------------------------------------

create or replace function public.host_name()
returns text
language sql stable security definer set search_path = public
as $$
  select name from public.members where is_admin order by name limit 1
$$;

create or replace function public.visitor_name()
returns text
language sql stable security definer set search_path = public
as $$
  select name from public.members where not is_admin order by name limit 1
$$;

-- ------------------------------------------------------------
-- Angaben prüfen
-- ------------------------------------------------------------

create or replace function public.check_request_values(
  p_kind text, p_overnight boolean,
  p_sd date, p_st time, p_ed date, p_et time,
  p_hin text, p_rueck text)
returns void
language plpgsql immutable set search_path = public
as $$
begin
  if p_kind is null or p_kind not in ('abholen', 'ins_bett') then
    raise exception 'Unbekannte Art der Anfrage';
  end if;
  if p_sd is null or p_st is null or p_ed is null or p_et is null then
    raise exception 'Bitte Beginn und Ende vollständig angeben';
  end if;
  if p_hin is null or p_hin not in ('host', 'guest')
     or p_rueck is null or p_rueck not in ('host', 'guest') then
    raise exception 'Bitte Hinweg und Rückweg angeben';
  end if;
  if p_kind = 'abholen' and p_overnight then
    raise exception 'Übernachtet wird nur dort, wo das Kind wohnt';
  end if;
  if p_overnight and p_ed <= p_sd then
    raise exception 'Bei Übernachtung muss das Ende an einem späteren Tag sein';
  end if;
  if not p_overnight and p_ed <> p_sd then
    raise exception 'Ohne Übernachtung liegen Beginn und Ende am selben Tag';
  end if;
  if (p_ed + p_et) <= (p_sd + p_st) then
    raise exception 'Das Ende muss nach dem Beginn liegen';
  end if;
end $$;

-- ------------------------------------------------------------
-- Texte für Telegram und den Verlauf
-- ------------------------------------------------------------

create or replace function public.fmt_day(d date)
returns text
language sql immutable set search_path = public
as $$
  select (array['Mo', 'Di', 'Mi', 'Do', 'Fr', 'Sa', 'So'])[extract(isodow from d)::int]
         || ', ' || to_char(d, 'DD.MM.YYYY')
$$;

create or replace function public.values_text(
  p_kind text, p_overnight boolean,
  p_sd date, p_st time, p_ed date, p_et time,
  p_hin text, p_rueck text)
returns text
language plpgsql stable security definer set search_path = public
as $$
declare
  host text := coalesce(public.host_name(), 'Elternteil 1');
  vis  text := coalesce(public.visitor_name(), 'Elternteil 2');
  t    text;
begin
  t := case
         when p_kind = 'abholen' then 'Der Kleine bei ' || vis
         when p_overnight then vis || ' übernachtet bei ' || host
         else vis || ' zu Besuch bei ' || host
       end || E'\n';

  if p_ed is null or p_et is null then
    t := t || public.fmt_day(p_sd) || ', ' || to_char(p_st, 'HH24:MI') || ' Uhr';
  elsif p_ed = p_sd then
    t := t || public.fmt_day(p_sd) || ', ' || to_char(p_st, 'HH24:MI')
           || ' bis ' || to_char(p_et, 'HH24:MI') || ' Uhr';
  else
    t := t || public.fmt_day(p_sd) || ', ' || to_char(p_st, 'HH24:MI') || ' Uhr'
           || ' bis ' || public.fmt_day(p_ed) || ', ' || to_char(p_et, 'HH24:MI') || ' Uhr';
  end if;

  if p_kind = 'abholen' then
    t := t || E'\nHinweg: ' || case p_hin
           when 'host'  then host || ' bringt den Kleinen'
           when 'guest' then vis || ' holt den Kleinen ab'
           else 'nicht angegeben' end;
    t := t || E'\nRückweg: ' || case p_rueck
           when 'host'  then host || ' holt den Kleinen ab'
           when 'guest' then vis || ' bringt den Kleinen zurück'
           else 'nicht angegeben' end;
  else
    t := t || E'\nHinweg: ' || case p_hin
           when 'host'  then host || ' holt ' || vis || ' ab'
           when 'guest' then vis || ' kommt selbst'
           else 'nicht angegeben' end;
    t := t || E'\nRückweg: ' || case p_rueck
           when 'host'  then host || ' fährt ' || vis || ' zurück'
           when 'guest' then vis || ' fährt selbst zurück'
           else 'nicht angegeben' end;
  end if;

  return t;
end $$;

create or replace function public.request_text(r public.requests)
returns text
language plpgsql stable security definer set search_path = public
as $$
declare
  t text;
begin
  t := public.values_text(r.kind, r.overnight, r.start_date, r.start_time,
                          r.end_date, r.end_time, r.hinweg, r.rueckweg);
  if r.note <> '' then
    t := t || E'\nNotiz: ' || r.note;
  end if;
  return t;
end $$;

create or replace function public.proposal_text(r public.requests)
returns text
language sql stable security definer set search_path = public
as $$
  select public.values_text(
    r.kind,
    (r.proposal ->> 'overnight')::boolean,
    (r.proposal ->> 'start_date')::date,
    (r.proposal ->> 'start_time')::time,
    (r.proposal ->> 'end_date')::date,
    (r.proposal ->> 'end_time')::time,
    r.proposal ->> 'hinweg',
    r.proposal ->> 'rueckweg')
  || case when coalesce(r.proposal ->> 'note', r.note) <> ''
          then E'\nNotiz: ' || coalesce(r.proposal ->> 'note', r.note)
          when r.note <> '' then E'\nNotiz: (entfernt)'
          else '' end
$$;

-- ------------------------------------------------------------
-- Benachrichtigung an beide: Telegram, auf Wunsch auch E-Mail
-- ------------------------------------------------------------

create or replace function public.send_note(p_head text, p_body text)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  v_token  text;
  v_url    text;
  v_resend text;
  v_from   text;
  v_msg    text;
  m        record;
begin
  -- Eine fehlgeschlagene Benachrichtigung darf das Speichern nie verhindern
  begin
    select value into v_token  from public.app_secrets where key = 'telegram_bot_token';
    select value into v_url    from public.app_secrets where key = 'app_url';
    select value into v_resend from public.app_secrets where key = 'resend_api_key';
    select value into v_from   from public.app_secrets where key = 'mail_from';

    v_msg := p_head || E'\n\n' || p_body;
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
                       'subject', 'Kind-Orga: ' || p_head,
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
end $$;

-- Im Verlauf festhalten und beide benachrichtigen
create or replace function public.log_and_notify(p_id uuid, p_actor text, p_head text, p_body text)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  insert into public.request_events (request_id, actor, summary, details)
  values (p_id, p_actor, p_head, p_body);
  perform public.send_note(p_head, p_body);
end $$;

-- ------------------------------------------------------------
-- Neue Anfrage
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
  new.proposal      := null;
  new.proposed_by   := null;
  new.proposed_at   := null;
  new.proposal_note := '';
  new.note          := btrim(coalesce(new.note, ''));
  new.overnight     := coalesce(new.overnight, false);
  if not new.overnight then
    new.end_date := new.start_date;
  end if;

  if new.start_date < today then
    raise exception 'Das Datum liegt in der Vergangenheit';
  end if;
  perform public.check_request_values(new.kind, new.overnight, new.start_date, new.start_time,
                                      new.end_date, new.end_time, new.hinweg, new.rueckweg);
  return new;
end $$;

drop trigger if exists requests_before_insert on public.requests;
create trigger requests_before_insert
  before insert on public.requests
  for each row execute function public.requests_before_insert();

create or replace function public.notify_request()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    perform public.log_and_notify(new.id, new.created_by,
      'Neue Anfrage von ' || new.created_by, public.request_text(new));
  end if;
  return new;
end $$;

drop trigger if exists requests_notify on public.requests;
create trigger requests_notify
  after insert on public.requests
  for each row execute function public.notify_request();

-- ------------------------------------------------------------
-- Annehmen, Ablehnen, Zurückziehen
-- ------------------------------------------------------------

create or replace function public.respond_request(p_id uuid, p_decision text, p_note text default '')
returns void
language plpgsql security definer set search_path = public
as $$
declare
  me   text := public.current_member_name();
  r    public.requests;
  v_note text := left(btrim(coalesce(p_note, '')), 500);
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
         response_note = v_note,
         proposal      = null,
         proposed_by   = null,
         proposed_at   = null,
         proposal_note = ''
   where id = p_id
   returning * into r;

  perform public.log_and_notify(r.id, me,
    me || ' hat die Anfrage von ' || r.created_by || ' ' || p_decision,
    public.request_text(r) || case when v_note <> '' then E'\nAntwort: ' || v_note else '' end);
end $$;

create or replace function public.withdraw_request(p_id uuid)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  me  text := public.current_member_name();
  r   public.requests;
  was text;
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
  was := r.status;

  update public.requests
     set status = 'zurueckgezogen',
         proposal = null, proposed_by = null, proposed_at = null, proposal_note = ''
   where id = p_id
   returning * into r;

  perform public.log_and_notify(r.id, me,
    case when was = 'angenommen'
         then me || ' hat den abgemachten Termin abgesagt'
         else me || ' hat die Anfrage zurückgezogen' end,
    public.request_text(r));
end $$;

-- ------------------------------------------------------------
-- Ändern, Gegenvorschlag, Änderungswunsch
--   eigene offene Anfrage      -> wird sofort geändert
--   offene Anfrage der anderen -> Gegenvorschlag
--   abgemachter Termin         -> Änderungswunsch
-- Auch die Notiz lässt sich so ändern.
-- Rückgabe: 'geaendert' oder 'vorgeschlagen'
-- ------------------------------------------------------------

-- Frühere Fassungen entfernen (hießen propose_change, ohne änderbare Notiz)
drop function if exists public.propose_change(uuid, boolean, date, time, date, time, text, text, text);
drop function if exists public.propose_change(uuid, boolean, date, time, date, time, text, text, text, text);
drop function if exists public.add_message(uuid, text);
drop function if exists public.post_message(uuid, text, text);
alter table public.request_events drop column if exists kind;

-- p_request_note: die Notiz der Anfrage, wie sie künftig lauten soll (null = unverändert).
-- Auch ein Vorschlag, der nur die Notiz ändert, ist ein gültiger Vorschlag.
create or replace function public.propose_edit(
  p_id uuid, p_overnight boolean,
  p_start_date date, p_start_time time, p_end_date date, p_end_time time,
  p_hinweg text, p_rueckweg text, p_note text default '', p_request_note text default null)
returns text
language plpgsql security definer set search_path = public
as $$
declare
  me      text := public.current_member_name();
  today   date := (now() at time zone 'Europe/Berlin')::date;
  r       public.requests;
  old_txt text;
  over    boolean := coalesce(p_overnight, false);
  ed      date := p_end_date;
  v_note    text := left(btrim(coalesce(p_note, '')), 500);
  v_note_ln text;
  v_new     text;
  v_prop    jsonb;
begin
  if me is null then
    raise exception 'Kein Zugriff';
  end if;

  select * into r from public.requests where id = p_id for update;
  if not found then
    raise exception 'Anfrage nicht gefunden';
  end if;
  if r.status not in ('offen', 'angenommen') then
    raise exception 'Diese Anfrage ist schon abgeschlossen';
  end if;
  if coalesce(r.end_date, r.start_date) < today then
    raise exception 'Dieser Termin ist schon vorbei';
  end if;

  if not over then
    ed := p_start_date;
  end if;
  v_new := case when p_request_note is null then r.note
                else left(btrim(p_request_note), 500) end;
  v_prop := jsonb_build_object(
    'overnight', over,
    'start_date', p_start_date, 'start_time', p_start_time,
    'end_date', ed, 'end_time', p_end_time,
    'hinweg', p_hinweg, 'rueckweg', p_rueckweg,
    'note', v_new);

  if r.overnight = over and r.start_date = p_start_date and r.start_time = p_start_time
     and r.end_date is not distinct from ed and r.end_time is not distinct from p_end_time
     and r.hinweg is not distinct from p_hinweg and r.rueckweg is not distinct from p_rueckweg
     and r.note = v_new then
    raise exception 'Es hat sich nichts geändert. Ändere Zeit, Weg oder Notiz.';
  end if;

  if r.proposal is not null and r.proposed_by <> me
     and (r.proposal || jsonb_build_object('note', coalesce(r.proposal ->> 'note', r.note))) = v_prop then
    raise exception 'Das ist genau der Vorschlag von %. Du kannst ihn annehmen.', r.proposed_by;
  end if;

  -- Nur die Notiz ändern geht auch bei einem Termin, der schon begonnen hat
  if p_start_date < today and p_start_date <> r.start_date then
    raise exception 'Das Datum liegt in der Vergangenheit';
  end if;
  perform public.check_request_values(r.kind, over, p_start_date, p_start_time, ed, p_end_time, p_hinweg, p_rueckweg);

  old_txt := public.request_text(r);
  v_note_ln := case when v_note <> '' then E'\nNachricht: ' || v_note else '' end;

  if r.status = 'offen' and r.created_by = me then
    update public.requests
       set overnight = over, start_date = p_start_date, start_time = p_start_time,
           end_date = ed, end_time = p_end_time, hinweg = p_hinweg, rueckweg = p_rueckweg,
           note = v_new,
           proposal = null, proposed_by = null, proposed_at = null, proposal_note = ''
     where id = p_id
     returning * into r;

    perform public.log_and_notify(r.id, me,
      me || ' hat die Anfrage geändert',
      E'Neu:\n' || public.request_text(r) || v_note_ln || E'\n\nBisher:\n' || old_txt);
    return 'geaendert';
  end if;

  update public.requests
     set proposal = v_prop,
         proposed_by = me, proposed_at = now(), proposal_note = v_note
   where id = p_id
   returning * into r;

  perform public.log_and_notify(r.id, me,
    case when r.status = 'offen'
         then 'Gegenvorschlag von ' || me || ' zur Anfrage von ' || r.created_by
         else 'Änderungswunsch von ' || me || ' zum abgemachten Termin' end,
    E'Vorschlag:\n' || public.proposal_text(r) || v_note_ln || E'\n\nBisher:\n' || old_txt);
  return 'vorgeschlagen';
end $$;

-- Den Vorschlag der anderen Person annehmen oder ablehnen
create or replace function public.answer_proposal(p_id uuid, p_accept boolean, p_note text default '')
returns void
language plpgsql security definer set search_path = public
as $$
declare
  me      text := public.current_member_name();
  today   date := (now() at time zone 'Europe/Berlin')::date;
  r       public.requests;
  who     text;
  what    text;
  v_note    text := left(btrim(coalesce(p_note, '')), 500);
  v_note_ln text;
begin
  if me is null then
    raise exception 'Kein Zugriff';
  end if;

  select * into r from public.requests where id = p_id for update;
  if not found then
    raise exception 'Anfrage nicht gefunden';
  end if;
  if r.proposal is null or r.status not in ('offen', 'angenommen') then
    raise exception 'Hier gibt es keinen offenen Vorschlag';
  end if;
  if r.proposed_by = me then
    raise exception 'Den eigenen Vorschlag kann nur die andere Person beantworten';
  end if;

  who     := r.proposed_by;
  what    := case when r.status = 'offen' then 'Gegenvorschlag' else 'Änderungswunsch' end;
  v_note_ln := case when v_note <> '' then E'\nAntwort: ' || v_note else '' end;

  if coalesce(p_accept, false) then
    if (r.proposal ->> 'start_date')::date < today
       and (r.proposal ->> 'start_date')::date <> r.start_date then
      raise exception 'Der Vorschlag liegt in der Vergangenheit';
    end if;

    update public.requests
       set overnight  = (r.proposal ->> 'overnight')::boolean,
           start_date = (r.proposal ->> 'start_date')::date,
           start_time = (r.proposal ->> 'start_time')::time,
           end_date   = (r.proposal ->> 'end_date')::date,
           end_time   = (r.proposal ->> 'end_time')::time,
           hinweg     = r.proposal ->> 'hinweg',
           rueckweg   = r.proposal ->> 'rueckweg',
           note       = coalesce(r.proposal ->> 'note', note),
           responded_by = case when r.status = 'offen' then who else responded_by end,
           responded_at = case when r.status = 'offen' then now() else responded_at end,
           status = 'angenommen',
           proposal = null, proposed_by = null, proposed_at = null, proposal_note = ''
     where id = p_id
     returning * into r;

    perform public.log_and_notify(r.id, me,
      me || ' hat den ' || what || ' von ' || who || ' angenommen',
      E'Abgemacht:\n' || public.request_text(r) || v_note_ln);
  else
    update public.requests
       set proposal = null, proposed_by = null, proposed_at = null, proposal_note = ''
     where id = p_id
     returning * into r;

    perform public.log_and_notify(r.id, me,
      me || ' hat den ' || what || ' von ' || who || ' abgelehnt',
      case when r.status = 'offen' then E'Die Anfrage ist weiter offen:\n' else E'Es bleibt bei:\n' end
        || public.request_text(r) || v_note_ln);
  end if;
end $$;

-- Den eigenen Vorschlag zurückziehen
create or replace function public.cancel_proposal(p_id uuid)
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
  if r.proposal is null then
    raise exception 'Hier gibt es keinen offenen Vorschlag';
  end if;
  if r.proposed_by <> me then
    raise exception 'Nur den eigenen Vorschlag kann man zurückziehen';
  end if;

  update public.requests
     set proposal = null, proposed_by = null, proposed_at = null, proposal_note = ''
   where id = p_id
   returning * into r;

  perform public.log_and_notify(r.id, me,
    me || ' hat den Vorschlag zurückgezogen',
    case when r.status = 'offen' then E'Die Anfrage ist weiter offen:\n' else E'Es bleibt bei:\n' end
      || public.request_text(r));
end $$;

-- ------------------------------------------------------------
-- Erinnerung per Telegram, 45 Minuten vor dem Abholen
-- Nur für abgemachte Termine, bei denen die Person ohne Auto
-- abgeholt wird (Besuch oder Übernachtung, Hinweg = 'host').
-- Läuft alle 5 Minuten über pg_cron.
-- ------------------------------------------------------------

-- Nachricht an genau eine Person
create or replace function public.send_note_to(p_member text, p_head text, p_body text)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  v_token  text;
  v_url    text;
  v_resend text;
  v_from   text;
  v_msg    text;
  m        record;
begin
  begin
    select value into v_token  from public.app_secrets where key = 'telegram_bot_token';
    select value into v_url    from public.app_secrets where key = 'app_url';
    select value into v_resend from public.app_secrets where key = 'resend_api_key';
    select value into v_from   from public.app_secrets where key = 'mail_from';

    v_msg := p_head || E'\n\n' || p_body;
    if coalesce(v_url, '') <> '' then
      v_msg := v_msg || E'\n\n' || v_url;
    end if;

    select email, telegram_chat_id into m from public.members where name = p_member;
    if not found then
      return;
    end if;

    if coalesce(v_token, '') <> '' and m.telegram_chat_id is not null then
      perform net.http_post(
        url     := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
        body    := jsonb_build_object('chat_id', m.telegram_chat_id, 'text', v_msg),
        headers := '{"Content-Type": "application/json"}'::jsonb,
        timeout_milliseconds := 5000
      );
    end if;

    if coalesce(v_resend, '') <> '' and coalesce(v_from, '') <> '' then
      perform net.http_post(
        url     := 'https://api.resend.com/emails',
        body    := jsonb_build_object(
                     'from', v_from,
                     'to', jsonb_build_array(m.email),
                     'subject', 'Kind-Orga: ' || p_head,
                     'text', v_msg),
        headers := jsonb_build_object(
                     'Content-Type', 'application/json',
                     'Authorization', 'Bearer ' || v_resend),
        timeout_milliseconds := 5000
      );
    end if;
  exception when others then
    raise warning 'Benachrichtigung fehlgeschlagen: %', sqlerrm;
  end;
end $$;

-- Fällige Erinnerungen verschicken. Rückgabe: Anzahl der Termine.
create or replace function public.send_reminders()
returns integer
language plpgsql security definer set search_path = public
as $$
declare
  host    text := public.host_name();
  vis     text := public.visitor_name();
  r       public.requests;
  v_start timestamptz;
  v_time  text;
  n       integer := 0;
begin
  if host is null or vis is null then
    return 0;
  end if;

  for r in
    select * from public.requests
     where status = 'angenommen'
       and kind = 'ins_bett'
       and hinweg = 'host'
       and start_date between (now() at time zone 'Europe/Berlin')::date - 1
                          and (now() at time zone 'Europe/Berlin')::date + 1
     for update skip locked
  loop
    v_start := (r.start_date + r.start_time) at time zone 'Europe/Berlin';
    continue when v_start <= now() or v_start > now() + interval '45 minutes';
    continue when r.reminded_for is not distinct from v_start;

    v_time := to_char(r.start_time, 'HH24:MI');
    update public.requests set reminded_for = v_start where id = r.id;

    perform public.send_note_to(vis,
      'Erinnerung: Um ' || v_time || ' Uhr wirst du von ' || host || ' abgeholt',
      public.request_text(r));
    perform public.send_note_to(host,
      'Erinnerung: Um ' || v_time || ' Uhr holst du ' || vis || ' ab',
      public.request_text(r));

    insert into public.request_events (request_id, actor, summary)
    values (r.id, 'Kind-Orga', 'Erinnerung an das Abholen um ' || v_time || ' Uhr verschickt');
    n := n + 1;
  end loop;

  return n;
end $$;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.schedule('kind-orga-erinnerung', '*/5 * * * *', 'select public.send_reminders()');
  -- Protokoll der Läufe klein halten
  perform cron.schedule('kind-orga-aufraeumen', '17 3 * * *',
    'delete from cron.job_run_details where end_time < now() - interval ''7 days''');
exception when others then
  raise notice 'Erinnerungen sind nicht aktiv (pg_cron fehlt): %', sqlerrm;
end $$;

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
           'host', public.host_name(),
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
  public.host_name(),
  public.visitor_name(),
  public.check_request_values(text, boolean, date, time, date, time, text, text),
  public.values_text(text, boolean, date, time, date, time, text, text),
  public.requests_before_insert(),
  public.notify_request(),
  public.send_note(text, text),
  public.log_and_notify(uuid, text, text, text),
  public.fmt_day(date),
  public.request_text(public.requests),
  public.proposal_text(public.requests),
  public.respond_request(uuid, text, text),
  public.withdraw_request(uuid),
  public.propose_edit(uuid, boolean, date, time, date, time, text, text, text, text),
  public.answer_proposal(uuid, boolean, text),
  public.cancel_proposal(uuid),
  public.send_note_to(text, text, text),
  public.send_reminders(),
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
  public.propose_edit(uuid, boolean, date, time, date, time, text, text, text, text),
  public.answer_proposal(uuid, boolean, text),
  public.cancel_proposal(uuid),
  public.whoami(),
  public.admin_set_bot(text, text, text),
  public.telegram_link_start(),
  public.telegram_link_check(),
  public.telegram_set_chat(bigint),
  public.telegram_unlink(),
  public.telegram_test()
to authenticated;
