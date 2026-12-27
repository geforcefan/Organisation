-- ============================================================
-- Kind-Orga: wer darf rein
-- Nach setup.sql ausführen. Die zwei Mail-Adressen ersetzen.
-- Den Bot-Token trägt der Admin später in der Seite selbst ein
-- (Mehr > Einrichtung), nicht hier.
-- ============================================================

insert into public.members (email, name, is_admin) values
  ('ERCANS-MAIL', 'Ercan', true),
  ('VANESSAS-MAIL', 'Vanessa', false)
on conflict (name) do update
  set email = excluded.email, is_admin = excluded.is_admin;
