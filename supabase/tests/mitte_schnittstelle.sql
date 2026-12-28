-- Test der Schnittstelle fuer die Middleware (mitte_*), nur mit erfundenen Daten.
-- Baut das Schema aus schema.sql und den Migrationen in einer LEEREN lokalen
-- Wegwerfdatenbank auf. Nie gegen das Supabase Projekt ausfuehren.
--
--   createdb feedback_test
--   psql -d feedback_test -f supabase/tests/mitte_schnittstelle.sql
--
-- Am Ende steht "alle Pruefungen bestanden", sonst bricht der Lauf mit Fehler ab.
\set ON_ERROR_STOP on
set client_min_messages = warning;

do $$
declare r text;
begin
  if to_regclass('public.feedback') is not null then
    raise exception 'Datenbank ist nicht leer, Test nur in einer Wegwerfdatenbank';
  end if;
  foreach r in array array['anon', 'authenticated', 'service_role'] loop
    if not exists (select 1 from pg_roles where rolname = r) then execute format('create role %I', r); end if;
  end loop;
end $$;

-- Wie bei Supabase: Neue Objekte bekommen zuerst Rechte fuer alle drei Rollen.
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;
grant usage on schema public to anon, authenticated, service_role;

\ir ../schema.sql
create table public.questions (id integer);
\ir ../migrations/20260929150147_feedback_views_nicht_oeffentlich.sql
\ir ../migrations/20260930103358_questions_entfernt.sql
\ir ../migrations/20261210144647_feedback_schreibrechte_eingeschraenkt.sql
\ir ../migrations/20261228033915_schnittstelle_mitte.sql

insert into public.studios (id, slug, name, type, google_review_url, bsport_venue_id, bsport_company_id) values
  ('00000000-0000-0000-0000-0000000000a1', 'teststadt-nord-ref', 'Teststudio Nord', 'reformer', 'https://example.org', 11, 1),
  ('00000000-0000-0000-0000-0000000000a2', 'teststadt-sued-mat', 'Teststudio Sued', 'matten', null, null, null);

insert into public.feedback (id, created_at, studio_id, stars, answer_1, answer_2, answer_3, comment,
                             bsport_teacher_id, bsport_class_id, bsport_class_started_at, attribution_status) values
  ('00000000-0000-0000-0000-000000000001', '2026-11-01 10:00+00', '00000000-0000-0000-0000-0000000000a1', 5, 'a', 'b', 'c', 'erfundener Text', 101, 501, '2026-11-01 08:00+00', 'matched'),
  ('00000000-0000-0000-0000-000000000002', '2026-11-02 10:00+00', '00000000-0000-0000-0000-0000000000a1', 4, null, null, null, null, 102, 502, '2026-11-02 08:00+00', 'matched'),
  ('00000000-0000-0000-0000-000000000003', '2026-11-02 10:00+00', '00000000-0000-0000-0000-0000000000a1', 1, null, null, null, E' \u00A0\tTeSt\n', 101, null, null, 'no_class_found'),
  ('00000000-0000-0000-0000-000000000004', '2026-11-03 10:00+00', '00000000-0000-0000-0000-0000000000a2', 3, null, null, null, 'Der Test am Anfang war gut', null, null, null, 'no_venue_mapping'),
  ('00000000-0000-0000-0000-000000000005', '2026-11-04 10:00+00', '00000000-0000-0000-0000-0000000000a2', 2, null, null, null, '', 102, null, null, 'matched');

-- Hilfen: pruefen und einen erwarteten Fehler festhalten.
create schema hilfe;
grant usage on schema hilfe to public;
create function hilfe.pruefe(p_was text, p_ok boolean) returns void language plpgsql as $$
begin
  if p_ok is distinct from true then raise exception 'FEHLGESCHLAGEN: %', p_was; end if;
end $$;
create function hilfe.fehler(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'kein Fehler';
exception when others then
  return sqlstate || ' ' || sqlerrm;
end $$;

set role anon;

-- 1. Zugang: ohne Eintrag, mit falschem, leerem und fehlendem Geheimnis immer dieselbe Antwort.
select hilfe.pruefe('ohne Eintrag gesperrt', hilfe.fehler($$select public.mitte_studios('geheimnis-nur-im-test')$$) = '28000 Zugang abgelehnt');
select hilfe.pruefe('ohne Eintrag gesperrt, leer', hilfe.fehler($$select public.mitte_studios('nicht eingerichtet')$$) = '28000 Zugang abgelehnt');
reset role;
insert into public.export_clients (name, token_sha256) values
  ('middleware', encode(sha256('geheimnis-nur-im-test'), 'hex')),
  ('anderes-system', encode(sha256('anderes-geheimnis'), 'hex'));
set role anon;
select hilfe.pruefe('abgelehnt: ' || coalesce(t, 'null'),
    hilfe.fehler(format('select public.mitte_studios(%L)', t)) = '28000 Zugang abgelehnt'
    and hilfe.fehler(format('select public.mitte_bewertungen(%L, p_seite => 0)', t)) = '28000 Zugang abgelehnt'
    and hilfe.fehler(format('select public.mitte_zuordnung(%L, %L, %L, 101, %L)', t,
      '00000000-0000-0000-0000-000000000001', 'bestaetigen', 'matched')) = '28000 Zugang abgelehnt')
  from unnest(array['falsch', '', null, 'anderes-geheimnis', encode(sha256('geheimnis-nur-im-test'), 'hex')]) t;
select hilfe.pruefe('Pruefung selbst nicht aufrufbar', hilfe.fehler($$select public.mitte_zugang_pruefen('geheimnis-nur-im-test')$$) like '42501%');
select hilfe.pruefe('Tabelle bleibt zu', hilfe.fehler('update public.feedback set stars = 5') like '42501%');
select hilfe.pruefe('anon sieht keine Bewertung', (select count(*) from public.feedback) = 0);
reset role;
select hilfe.pruefe('keine Ausfuehrung ueber public oder authenticated: ' || p.proname,
    not has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('service_role', p.oid, 'execute'))
  from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname like 'mitte%';
select hilfe.pruefe('search_path leer: ' || p.proname, p.prosecdef and 'search_path=""' = any (p.proconfig))
  from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname like 'mitte%';
select hilfe.pruefe('Fehlversuche ohne Spur', (select last_used_at is null from public.export_clients where name = 'middleware'));
set role anon;

-- 2. Studios: genau vier Felder.
select hilfe.pruefe('Studios', public.mitte_studios('geheimnis-nur-im-test') = '{"studios": [
  {"slug": "teststadt-nord-ref", "name": "Teststudio Nord", "bsport_venue_id": 11, "bsport_company_id": 1},
  {"slug": "teststadt-sued-mat", "name": "Teststudio Sued", "bsport_venue_id": null, "bsport_company_id": null}]}'::jsonb);

-- 3. Bewertungen
create function pg_temp.b(p_sql text) returns jsonb language plpgsql as $$
declare v jsonb;
begin
  execute 'select public.mitte_bewertungen(''geheimnis-nur-im-test''' || p_sql || ')' into v;
  return v;
end $$;
create function pg_temp.nr(p jsonb) returns text language sql as $$
  select coalesce(string_agg(right(e ->> 'id', 1), ',' order by o), '') from jsonb_array_elements(p -> 'bewertungen') with ordinality x(e, o)
$$;
select hilfe.pruefe('Sortierung, gleiche Zeit nach id', pg_temp.nr(pg_temp.b('')) = '5,4,3,2,1');
select hilfe.pruefe('Seiten', pg_temp.nr(pg_temp.b(', p_je_seite => 2')) = '5,4'
  and pg_temp.nr(pg_temp.b(', p_je_seite => 2, p_seite => 2')) = '3,2'
  and pg_temp.nr(pg_temp.b(', p_je_seite => 2, p_seite => 3')) = '1'
  and pg_temp.b(', p_je_seite => 2, p_seite => 4') = '{"gesamt": 5, "seite": 4, "je_seite": 2, "bewertungen": []}');
select hilfe.pruefe('Filter Studios', pg_temp.nr(pg_temp.b(', p_slugs => array[''teststadt-sued-mat'']')) = '5,4' and pg_temp.nr(pg_temp.b(', p_slugs => array[]::text[]')) = '');
select hilfe.pruefe('Filter Zeitraum, seit zaehlt mit, bis nicht',
  pg_temp.nr(pg_temp.b(', p_seit => ''2026-11-02 10:00+00'', p_bis => ''2026-11-03 10:00+00''')) = '3,2');
select hilfe.pruefe('Filter Lehrkraft', pg_temp.nr(pg_temp.b(', p_lehrkraft => 101')) = '3,1');
select hilfe.pruefe('Filter ids', pg_temp.nr(pg_temp.b(', p_ids => array[''00000000-0000-0000-0000-000000000004'']::uuid[]')) = '4');
select hilfe.pruefe('Felder ohne Kommentartext', pg_temp.b(', p_seite => 5, p_je_seite => 1') -> 'bewertungen' = '[{
  "id": "00000000-0000-0000-0000-000000000001", "created_at": "2026-11-01T10:00:00+00:00", "studio_slug": "teststadt-nord-ref",
  "stars": 5, "answer_1": "a", "answer_2": "b", "answer_3": "c", "bsport_teacher_id": 101, "bsport_class_id": 501,
  "attribution_status": "matched", "ist_test": false, "hat_kommentar": true}]'::jsonb);
select hilfe.pruefe('kein Kommentar ohne Schalter', not exists (select 1 from jsonb_array_elements(pg_temp.b('') -> 'bewertungen') e where e ? 'comment'));
select hilfe.pruefe('Kommentar nur mit Schalter', (select count(*) = 5 and count(*) filter (where e ->> 'comment' = 'erfundener Text') = 1
  from jsonb_array_elements(pg_temp.b(', p_mit_kommentar => true') -> 'bewertungen') e where e ? 'comment'));
reset role;
begin;
update public.feedback set comment = repeat(E'\x01', 5000), answer_1 = repeat(E'\x01', 5000), answer_2 = repeat('b', 101), answer_3 = repeat('c', 100)
  where id::text like '%1';
select hilfe.pruefe('Texte mit Hoechstlaenge', (select length(e ->> 'comment') = 3000 and length(e ->> 'answer_1') = 100 and length(e ->> 'answer_2') = 100
    and length(e ->> 'answer_3') = 100 and octet_length(e::text) * 1000 < 20 * 1024 * 1024
  from jsonb_array_elements(pg_temp.b(', p_seite => 5, p_je_seite => 1, p_mit_kommentar => true') -> 'bewertungen') e));
rollback;
set role anon;
select hilfe.pruefe('ist_test und hat_kommentar', (select string_agg(right(e ->> 'id', 1) || (e ->> 'ist_test') || (e ->> 'hat_kommentar'), ' ' order by e ->> 'id')
  from jsonb_array_elements(pg_temp.b('') -> 'bewertungen') e) = '1falsetrue 2falsefalse 3truetrue 4falsetrue 5falsefalse');
select hilfe.pruefe('Eingabe ungueltig: ' || a, hilfe.fehler('select public.mitte_bewertungen(''geheimnis-nur-im-test'', ' || a || ')') = 'PT400 Eingabe ungueltig')
  from unnest(array['p_seite => 0', 'p_seite => null', 'p_je_seite => 1001', 'p_je_seite => 0', 'p_mit_kommentar => null',
    'p_slugs => array_fill(''x''::text, array[201])', 'p_ids => array_fill(gen_random_uuid(), array[201])']) a;

-- 4. Zuordnung
create function pg_temp.z(p_nr text, p_rest text) returns text language plpgsql as $$
declare v jsonb;
begin
  execute format('select public.mitte_zuordnung(%L, %L, %s)', 'geheimnis-nur-im-test', '00000000-0000-0000-0000-00000000000' || p_nr, p_rest) into v;
  return concat_ws(' ', v ->> 'studio_slug', coalesce(v ->> 'bsport_teacher_id', 'null'), v ->> 'attribution_status');
exception when others then return sqlstate;
end $$;
select hilfe.pruefe('unbekannte Bewertung', pg_temp.z('9', $$'bestaetigen', null, null$$) = 'PT404');
select hilfe.pruefe('Eingabe ungueltig: ' || a, pg_temp.z('1', a) = 'PT400') from unnest(array[
  $$'loeschen', 101, 'matched'$$, $$null, 101, 'matched'$$, $$'umtragen', 101, 'matched'$$, $$'umtragen', 101, 'matched', 0$$,
  $$'bestaetigen', 101, 'matched', 103$$, $$'zuruecknehmen', 101, 'matched', p_auto => true$$, $$'umtragen', 101, 'matched', 103, null$$]) a;
select hilfe.pruefe('Lehrkraft weicht ab', pg_temp.z('1', $$'umtragen', 102, 'matched', 103$$) = 'PT409');
select hilfe.pruefe('Status weicht ab', pg_temp.z('1', $$'umtragen', 101, null, 103$$) = 'PT409');
select hilfe.pruefe('null ist ein Stand', pg_temp.z('4', $$'umtragen', 101, 'no_venue_mapping', 103$$) = 'PT409');
select hilfe.pruefe('ohne Herkunft kein Zuruecknehmen', pg_temp.z('1', $$'zuruecknehmen', 101, 'matched'$$) = 'PT422');
reset role;
create table hilfe.vorher as select * from public.feedback;
select hilfe.pruefe('Ablehnungen aendern nichts', (select count(*) from hilfe.vorher where bsport_teacher_id_original is not null) = 0
  and (select count(*) from hilfe.vorher where id::text like '%1' and bsport_class_id = 501 and attribution_status = 'matched') = 1);
set role anon;
select hilfe.pruefe('umtragen von Hand', pg_temp.z('1', $$'umtragen', 101, 'matched', 103$$) = 'teststadt-nord-ref 103 manually_corrected');
select hilfe.pruefe('zweiter Versuch mit altem Stand', pg_temp.z('1', $$'umtragen', 101, 'matched', 103$$) = 'PT409');
select hilfe.pruefe('erneut umtragen, automatisch', pg_temp.z('1', $$'umtragen', 103, 'manually_corrected', 104, true$$) = 'teststadt-nord-ref 104 auto_corrected_by_name');
reset role;
select hilfe.pruefe('Herkunft bleibt die erste, Kurs faellt weg', (select bsport_teacher_id_original = 101 and bsport_class_id is null and bsport_class_started_at is null
  from public.feedback where id::text like '%1'));
set role anon;
select hilfe.pruefe('zuruecknehmen', pg_temp.z('1', $$'zuruecknehmen', 104, 'auto_corrected_by_name'$$) = 'teststadt-nord-ref 101 matched');
select hilfe.pruefe('bestaetigen', pg_temp.z('2', $$'bestaetigen', 102, 'matched'$$) = 'teststadt-nord-ref 102 confirmed_correct');
select hilfe.pruefe('ohne Lehrkraft umtragen', pg_temp.z('4', $$'umtragen', null, 'no_venue_mapping', 103$$) = 'teststadt-sued-mat 103 manually_corrected');
select hilfe.pruefe('ohne fruehere Lehrkraft kein Zuruecknehmen', pg_temp.z('4', $$'zuruecknehmen', 103, 'manually_corrected'$$) = 'PT422');
reset role;
select hilfe.pruefe('bestaetigen laesst den Kurs stehen', (select bsport_class_id = 502 and bsport_teacher_id_original is null from public.feedback where id::text like '%2'));
select hilfe.pruefe('nur die Felder der Zuordnung geaendert', not exists (
  select to_jsonb(f) - array['bsport_teacher_id', 'bsport_teacher_id_original', 'bsport_class_id', 'bsport_class_started_at', 'attribution_status'] from public.feedback f
  except
  select to_jsonb(v) - array['bsport_teacher_id', 'bsport_teacher_id_original', 'bsport_class_id', 'bsport_class_started_at', 'attribution_status'] from hilfe.vorher v));
select hilfe.pruefe('letzter Aufruf vermerkt', (select last_used_at is not null from public.export_clients where name = 'middleware')
  and (select last_used_at is null from public.export_clients where name = 'anderes-system'));

\echo alle Pruefungen bestanden
