-- Von aussen (anon, authenticated) darf nur noch das geschrieben werden, was das
-- Formular sendet. Lehrkraft, Kurs, Status und Zeitpunkt setzt nur der Server.
-- Lesen bleibt per RLS geregelt (keine SELECT Policy auf feedback).
revoke insert, update, delete, truncate, references, trigger on public.feedback from anon, authenticated;
grant insert (id, studio_id, studio_slug, stars, answer_1, answer_2, answer_3, answer_4, answer_5, comment)
  on public.feedback to anon;

-- studios ist nur zum Lesen da.
revoke insert, update, delete, truncate, references, trigger on public.studios from anon, authenticated;

-- Der Slug folgt immer der studio_id, damit Zuordnung und Rate Limit nicht
-- ueber einen abweichenden Slug ausgehebelt werden koennen. Der Triggername
-- sortiert vor feedback_rate_limit_trigger, laeuft also zuerst.
create or replace function public.feedback_slug_aus_studio()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_slug text;
begin
  select s.slug into v_slug from public.studios s where s.id = new.studio_id;
  if v_slug is null then
    raise exception 'Unbekanntes Studio';
  end if;
  new.studio_slug := v_slug;
  return new;
end;
$$;
revoke execute on function public.feedback_slug_aus_studio() from public, anon, authenticated;

drop trigger if exists feedback_a_slug_aus_studio on public.feedback;
create trigger feedback_a_slug_aus_studio
  before insert on public.feedback
  for each row execute function public.feedback_slug_aus_studio();

-- Rate Limit mit festem search_path (zaehlt jetzt verlaesslich, weil created_at
-- von aussen nicht mehr gesetzt werden kann).
create or replace function public.check_feedback_rate_limit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  recent_count integer;
begin
  select count(*) into recent_count
  from public.feedback
  where studio_slug = new.studio_slug
    and created_at > now() - interval '1 hour';

  if recent_count >= 60 then
    raise exception 'Rate limit exceeded: too many submissions for this studio.';
  end if;

  return new;
end;
$$;
revoke execute on function public.check_feedback_rate_limit() from public, anon, authenticated;
