# YTTP Studio Feedback

QR-Code-Feedback für die YTTP Studios. Gäste scannen nach dem Kurs einen Aushang,
bewerten auf `feedback.yttp.de` und die Bewertung wird automatisch dem Kurs und der
Lehrkraft zugeordnet, die zuletzt im Studio unterrichtet hat.

## Wie es zusammenhängt

```
QR-Aushang  ->  feedback.yttp.de/?studio=<slug>   (index.html, GitHub Pages)
                  |  liest studios, schreibt feedback (Anon Key, RLS)
                  v
            Supabase "feedback loop studios" (sjnrqfqjfqpdjhukgiue)
                  |  Edge Function attribute-teacher
                  v
            bsport: zuletzt beendeter Kurs an der Venue -> Lehrkraft

Gelesen von:  PayScale Dashboard (Service Key, inkl. Kommentare)
              Management Dashboard (export_for_management, ohne Kommentare)
```

## Inhalt

| Pfad | Was |
|---|---|
| `index.html` | Das Formular. Einzige Seite, die Gäste sehen. |
| `CNAME` | Custom Domain für GitHub Pages. Nicht löschen. |
| `qr/make_qr.py` | Erzeugt den Aushang "RATE YOUR CLASS!" pro Studio. |
| `qr/vorlage/` | Die Illustrator-Vorlagen V1 und V2, QR-Code als Platzhalter. |
| `qr/druck/` | **Die Druckdateien**, pro Studio V1 und V2 als SVG, PDF, EPS. Gleicher Stand wie `03_Studios/QR Codes` im Drive. |
| `supabase/functions/attribute-teacher/` | Quelle der Edge Function zur Lehrer-Zuordnung. |
| `supabase/schema.sql` | Stand der Tabellen, Policies und Views zum Nachlesen. |
| `supabase/migrations/` | Schemaänderungen ab 29. September 2026. |
| `supabase/tests/` | Test der Schnittstelle für die YTTP Middleware, nur für eine lokale Wegwerfdatenbank. |
| `docs/NEUES-STUDIO.md` | **Ablauf für ein neues Studio.** |

## Betrieb

- **Deploy:** Push auf `main` veröffentlicht `index.html` über GitHub Pages
  (Legacy Build, Branch `main`, Wurzel). Kein Build-Schritt.
- **DNS:** bei IONOS. `feedback.yttp.de` ist ein CNAME auf `yttp-your-transformation-to-power.github.io`.
  `yttp.de` ist in der GitHub Organisation als Pages Domain verifiziert (TXT Eintrag
  `_github-pages-challenge-YTTP-Your-Transformation-to-Power`, seit 29. September 2026).
  Den TXT Eintrag nie löschen, sonst fällt die Verifizierung weg.
- **Edge Function:** wird nicht automatisch aus dem Repo deployt. Änderungen hier
  committen und über Supabase deployen (MCP `deploy_edge_function` oder
  `supabase functions deploy attribute-teacher`). Danach prüfen, dass Repo und
  deployte Version übereinstimmen.
- **Secrets:** `MITTE_TOOL_API_URL` und `MITTE_TOOL_API_SCHLUESSEL` in den Function Secrets von Supabase. Alle Abrufe bei
  bsport laufen über die YTTP Middleware, einen eigenen Schlüssel für bsport gibt es hier nicht.

## Schnittstelle für die YTTP Middleware

Drei Datenbankfunktionen, aufrufbar nur mit eigenem Geheimnis. In `export_clients` liegt unter dem Namen `middleware`
nur dessen SHA-256 Hash. Ohne diesen Eintrag lehnen sie jeden Aufruf ab.

| Funktion | Was |
|---|---|
| `mitte_studios` | Slug, Name, Venue und Company je Studio. |
| `mitte_bewertungen` | Bewertungen seitenweise mit Gesamtzahl, gefiltert nach Zeitraum, Studios, Lehrkraft oder Kennung. Der Kommentartext kommt nur auf ausdrückliche Anfrage mit, höchstens 3000 Zeichen. |
| `mitte_zuordnung` | Trägt eine Bewertung auf eine andere Lehrkraft um, bestätigt die Zuordnung oder nimmt eine Korrektur zurück. Hat sich der Stand inzwischen geändert, wird nichts geschrieben. |

Parameter und Fehlercodes stehen in der Migration `20261228033915_schnittstelle_mitte.sql`. Test:

```bash
createdb feedback_test
psql -d feedback_test -f supabase/tests/mitte_schnittstelle.sql
```

## Studios

Aktueller Bestand in der Tabelle `studios`, Stand 29. Oktober 2026:

| Slug | bsport Company | bsport Venue |
|---|---|---|
| `berlin-backfabrik-ref` | 3984 | 22980 |
| `berlin-bkiez-ref` | 3984 | 18751 |
| `berlin-cburg-ref` | 3984 | 16151 |
| `berlin-fhain-ref` | 3984 | 18750 |
| `berlin-kudamm-strength` | 3984 | 22981 |
| `berlin-rberger-ref` | 3984 | 13580 |
| `duesseldorf-bilk-ref` | 5546 | 21091 |
| `hamburg-nstadt-ref` | 5547 | 18529 |
| `hamburg-ottensen-ref` | 5547 | 22790 |
| `koeln-belgisches-mat` | 2562 | 9160 |
| `koeln-belgisches-ref` | 2562 | 12525 |
| `koeln-belgisches-strength` | 2562 | 19028 |
| `koeln-ehrenfeld-ref` | 2562 | 22978 |
| `koeln-ehrenfeld-strength` | 2562 | 22979 |
| `koeln-suedstadt-ref` | 2562 | 13181 |

Maßgeblich ist immer die Tabelle, nicht diese Liste.
