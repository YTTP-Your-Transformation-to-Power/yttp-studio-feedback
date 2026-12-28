-- Schnittstelle fuer die YTTP Middleware: drei Funktionen statt eines Schluessels
-- fuer die ganze Datenbank. Gleiches Muster wie export_for_management(): Aufruf mit
-- eigenem Geheimnis, in export_clients liegt nur der SHA-256 Hash.
--
-- Der Eintrag 'middleware' in export_clients wird NICHT hier angelegt, weil dieses
-- Repo oeffentlich ist. Ohne ihn lehnen alle drei Funktionen jeden Aufruf ab.
--
-- Fehler tragen SQLSTATE PTxyz, daraus macht PostgREST den HTTP Status xyz:
--   28000 (403) Geheimnis fehlt, ist falsch oder nicht eingerichtet, immer gleich
--   PT400 Eingabe ungueltig, PT404 Bewertung unbekannt,
--   PT409 Stand hat sich geaendert, PT422 keine urspruengliche Zuordnung gespeichert

-- Prueft das Geheimnis. Verglichen werden nicht die Hashes selbst, sondern beide noch
-- einmal zusammen mit einem Zufallswert gehasht: So sagt die Dauer des Vergleichs
-- nichts ueber den gespeicherten Wert. Der Ablauf ist ohne Eintrag derselbe.
create function public.mitte_zugang_pruefen(p_token text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_soll   text;
  v_ist    text := pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(coalesce(p_token, ''), 'UTF8')), 'hex');
  v_zufall text := pg_catalog.gen_random_uuid()::text;
begin
  select c.token_sha256 into v_soll from public.export_clients c where c.name = 'middleware';

  if pg_catalog.sha256(pg_catalog.convert_to(v_zufall || v_ist, 'UTF8'))
     is distinct from
     pg_catalog.sha256(pg_catalog.convert_to(v_zufall || coalesce(v_soll, 'nicht eingerichtet'), 'UTF8'))
  then
    raise exception 'Zugang abgelehnt' using errcode = '28000';
  end if;

  update public.export_clients set last_used_at = pg_catalog.now() where name = 'middleware';
end;
$$;

create function public.mitte_studios(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.mitte_zugang_pruefen(p_token);

  return pg_catalog.jsonb_build_object('studios', coalesce((
    select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'slug', s.slug,
      'name', s.name,
      'bsport_venue_id', s.bsport_venue_id,
      'bsport_company_id', s.bsport_company_id
    ) order by s.slug)
    from public.studios s
  ), '[]'::jsonb));
end;
$$;

-- Bewertungen, neueste zuerst. p_seit zaehlt mit, p_bis nicht. gesamt zaehlt alle
-- Treffer der Filter, unabhaengig von der Seite. Der Kommentar steht nur mit
-- p_mit_kommentar in der Antwort, sonst fehlt das Feld ganz. Texte kommen mit fester
-- Hoechstlaenge (Kommentar 3000 Zeichen, Antworten 100), damit eine Seite nie zu gross
-- wird. Gespeichert bleibt der ganze Text, die Kennzeichen beziehen sich auf ihn.
create function public.mitte_bewertungen(
  p_token         text,
  p_slugs         text[]      default null,
  p_seit          timestamptz default null,
  p_bis           timestamptz default null,
  p_lehrkraft     integer     default null,
  p_ids           uuid[]      default null,
  p_seite         integer     default 1,
  p_je_seite      integer     default 500,
  p_mit_kommentar boolean     default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  -- Was trim() in JavaScript entfernt. btrim() ohne Liste nimmt nur Leerzeichen.
  c_leer constant text :=
    E'\t\n\u000B\f\r \u00A0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF';
  v_antwort jsonb;
begin
  perform public.mitte_zugang_pruefen(p_token);

  if p_seite is null or p_seite not between 1 and 100000
     or p_je_seite is null or p_je_seite not between 1 and 1000
     or p_mit_kommentar is null
     or pg_catalog.cardinality(p_slugs) > 200
     or pg_catalog.cardinality(p_ids) > 200
  then
    raise exception 'Eingabe ungueltig' using errcode = 'PT400';
  end if;

  with treffer as materialized (
    select f.*
    from public.feedback f
    where f.studio_slug is not null
      and (p_slugs is null or f.studio_slug = any (p_slugs))
      and (p_seit is null or f.created_at >= p_seit)
      and (p_bis is null or f.created_at < p_bis)
      and (p_lehrkraft is null or f.bsport_teacher_id = p_lehrkraft)
      and (p_ids is null or f.id = any (p_ids))
  ), seite as (
    select t.*
    from treffer t
    order by t.created_at desc nulls last, t.id desc
    limit p_je_seite offset (p_seite - 1) * p_je_seite
  )
  select pg_catalog.jsonb_build_object(
    'gesamt', (select pg_catalog.count(*) from treffer),
    'seite', p_seite,
    'je_seite', p_je_seite,
    'bewertungen', coalesce(pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', s.id,
        'created_at', s.created_at,
        'studio_slug', s.studio_slug,
        'stars', s.stars,
        'answer_1', pg_catalog.left(s.answer_1, 100),
        'answer_2', pg_catalog.left(s.answer_2, 100),
        'answer_3', pg_catalog.left(s.answer_3, 100),
        'bsport_teacher_id', s.bsport_teacher_id,
        'bsport_class_id', s.bsport_class_id,
        'attribution_status', s.attribution_status,
        -- Testeintrag: Der Kommentar besteht nur aus dem Wort test.
        'ist_test', coalesce(pg_catalog.lower(pg_catalog.btrim(s.comment, c_leer)) = 'test', false),
        'hat_kommentar', coalesce(s.comment <> '', false)
      ) || case when p_mit_kommentar
             then pg_catalog.jsonb_build_object('comment', pg_catalog.left(s.comment, 3000))
             else '{}'::jsonb
           end
      order by s.created_at desc nulls last, s.id desc
    ), '[]'::jsonb)
  ) into v_antwort
  from seite s;

  return v_antwort;
end;
$$;

-- Zuordnung einer Bewertung zur Lehrkraft aendern. p_erwartet_lehrkraft und
-- p_erwartet_status sind der Stand, den der Aufrufer gelesen hat (auch null ist ein
-- Stand, deshalb ohne Vorgabewert). Pruefen und Schreiben laufen unter einer
-- Zeilensperre, geaendert werden nur die fuenf Felder der Zuordnung.
create function public.mitte_zuordnung(
  p_token              text,
  p_id                 uuid,
  p_aktion             text,
  p_erwartet_lehrkraft integer,
  p_erwartet_status    text,
  p_lehrkraft          integer default null,
  p_auto               boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_alt public.feedback%rowtype;
  v_neu public.feedback%rowtype;
begin
  perform public.mitte_zugang_pruefen(p_token);

  if p_id is null
     or p_aktion is null or p_aktion not in ('umtragen', 'bestaetigen', 'zuruecknehmen')
     or p_auto is null
     or (p_aktion = 'umtragen' and coalesce(p_lehrkraft, 0) < 1)
     or (p_aktion <> 'umtragen' and (p_lehrkraft is not null or p_auto))
  then
    raise exception 'Eingabe ungueltig' using errcode = 'PT400';
  end if;

  select f.* into v_alt from public.feedback f where f.id = p_id for update;
  if not found then
    raise exception 'Bewertung nicht gefunden' using errcode = 'PT404';
  end if;

  if v_alt.bsport_teacher_id is distinct from p_erwartet_lehrkraft
     or v_alt.attribution_status is distinct from p_erwartet_status
  then
    raise exception 'Stand hat sich geaendert' using errcode = 'PT409';
  end if;

  if p_aktion = 'umtragen' then
    -- Die Herkunft wird nur beim ersten Mal gesichert. Der Kurs faellt weg, weil nur
    -- die Lehrkraft bekannt ist.
    update public.feedback f
    set bsport_teacher_id          = p_lehrkraft,
        bsport_teacher_id_original = coalesce(f.bsport_teacher_id_original, f.bsport_teacher_id),
        bsport_class_id            = null,
        bsport_class_started_at    = null,
        attribution_status         = case when p_auto then 'auto_corrected_by_name' else 'manually_corrected' end
    where f.id = p_id
    returning f.* into v_neu;
  elsif p_aktion = 'bestaetigen' then
    update public.feedback f
    set attribution_status = 'confirmed_correct'
    where f.id = p_id
    returning f.* into v_neu;
  else
    if v_alt.bsport_teacher_id_original is null then
      raise exception 'Keine urspruengliche Zuordnung gespeichert' using errcode = 'PT422';
    end if;
    update public.feedback f
    set bsport_teacher_id          = f.bsport_teacher_id_original,
        bsport_teacher_id_original = null,
        attribution_status         = 'matched'
    where f.id = p_id
    returning f.* into v_neu;
  end if;

  return pg_catalog.jsonb_build_object(
    'id', v_neu.id,
    'studio_slug', v_neu.studio_slug,
    'bsport_teacher_id', v_neu.bsport_teacher_id,
    'attribution_status', v_neu.attribution_status
  );
end;
$$;

-- Aufrufbar nur ueber die Rolle anon, der Schutz ist das Geheimnis. Die Pruefung
-- selbst ruft niemand von aussen auf.
revoke execute on function public.mitte_zugang_pruefen(text) from public, anon, authenticated, service_role;
revoke execute on function public.mitte_studios(text) from public, anon, authenticated, service_role;
revoke execute on function public.mitte_bewertungen(text, text[], timestamptz, timestamptz, integer, uuid[], integer, integer, boolean)
  from public, anon, authenticated, service_role;
revoke execute on function public.mitte_zuordnung(text, uuid, text, integer, text, integer, boolean)
  from public, anon, authenticated, service_role;

grant execute on function public.mitte_studios(text) to anon;
grant execute on function public.mitte_bewertungen(text, text[], timestamptz, timestamptz, integer, uuid[], integer, integer, boolean) to anon;
grant execute on function public.mitte_zuordnung(text, uuid, text, integer, text, integer, boolean) to anon;

comment on function public.mitte_studios(text) is
  'Studios fuer die YTTP Middleware. Nur mit Geheimnis, Hash in export_clients.';
comment on function public.mitte_bewertungen(text, text[], timestamptz, timestamptz, integer, uuid[], integer, integer, boolean) is
  'Bewertungen seitenweise fuer die YTTP Middleware. Kommentartext nur mit p_mit_kommentar.';
comment on function public.mitte_zuordnung(text, uuid, text, integer, text, integer, boolean) is
  'Aendert nur die Zuordnung einer Bewertung zur Lehrkraft, mit Pruefung des erwarteten Stands.';
