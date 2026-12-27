# Kind-Orga

Anfragen rund ums Kind zwischen Ercan und Vanessa, ohne direkten Kontakt:
Abholen, Ins-Bett-Bringen, Übernachtung. Die andere Person nimmt an oder lehnt ab.
Beide bekommen bei jeder Anfrage und jeder Antwort eine Telegram-Nachricht.

## Aufbau

| Teil | Wo | Wofür |
|---|---|---|
| `index.html` | GitHub Pages | die Seite selbst |
| `config.js` | GitHub Pages | Adresse und öffentlicher Schlüssel des Supabase-Projekts |
| `supabase/setup.sql` | Supabase | Tabellen, Zugriffsregeln, Benachrichtigungen |
| `supabase/eintragen.sql` | Supabase | die zwei Mail-Adressen, die rein dürfen |

Die Seite ist öffentlich erreichbar, zeigt aber nur einen Login. Die Daten liegen in
Supabase und sind nur für die zwei eingetragenen Mail-Adressen lesbar.

## Einrichtung

1. **Datenbank:** `supabase/setup.sql` im Supabase SQL Editor ausführen.
2. **Wer darf rein:** in `supabase/eintragen.sql` die zwei Mail-Adressen einsetzen und ausführen.
3. **Registrierung freischalten:** in Supabase unter Authentication, Sign In / Providers, Email
   den Schalter "Confirm email" ausschalten und speichern. Ohne das kann sich Vanessa nicht
   registrieren, weil Supabase Bestätigungsmails nur an das eigene Team verschickt.
4. **Seite veröffentlichen:** im Repo unter Settings, Pages als Quelle den Branch `main`
   und den Ordner `/ (root)` wählen.
5. **Erstes Mal öffnen:** auf der Seite "Zum ersten Mal hier?" wählen, eigene Mail eingeben
   und ein Passwort aussuchen. Vanessa macht dasselbe mit ihrer Mail.
6. **Telegram-Bot:** in Telegram bei `@BotFather` mit `/newbot` einen Bot erstellen.
   Den Token trägt Ercan in der Seite unter Mehr, Einrichtung ein.
7. **Telegram verbinden:** beide tippen unter Mehr auf "Telegram verbinden" und folgen den drei Schritten.

## Gut zu wissen

- Anfragen lassen sich nicht löschen oder nachträglich ändern. Jede Anfrage bleibt mit
  Antwort und Zeitpunkt im Verlauf stehen.
- Der Bot-Token liegt nur in der Datenbank (Tabelle `app_secrets`) und ist über die Seite
  nicht lesbar. Er gehört nie ins Repo.
- In `config.js` steht nur der öffentliche "Publishable key". Der "Secret key" gehört dort nie hin.
- Passwort vergessen: In Supabase unter Authentication, Users den Benutzer löschen.
  Danach kann sich die Person mit derselben Mail neu registrieren.
- Ercan verwaltet das Supabase-Projekt und hat damit technisch Zugriff auf alle Daten.
- E-Mail zusätzlich zu Telegram ist vorbereitet (Resend). Dafür in `app_secrets` die Werte
  `resend_api_key` und `mail_from` setzen. Das braucht eine eigene, bei Resend bestätigte Domain.
- Solange `config.js` leer ist, läuft die Seite als Vorschau mit Beispieldaten.
