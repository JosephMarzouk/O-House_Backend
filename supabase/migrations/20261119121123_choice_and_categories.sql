-- Single-choice questions and question categories (19 Nov).
--
-- 1. A question may be type 'choice' with options [{id, text_en, text_ar}]. Staff pick one; the
--    answer stored is the option's id. correct = {"in": [ids]} lists the acceptable options; any
--    other pick becomes a follow-up (answer_ok), the same way a wrong yes/no does.
-- 2. A place (templates row) keeps an ordered list of categories [{id, name_en, name_ar}]; each
--    question may carry category_id. Checklists copy the category's id and names onto each
--    assignment_items row, so renaming or deleting a category later never changes old checklists.
--    Rounds and multi-place tasks may list, per place entry, the categories to include
--    ("categories": [ids]; missing = all). Questions without a category are always included.
--
-- No function changes its parameters.

alter table public.templates
  add column if not exists categories jsonb not null default '[]'::jsonb;

alter table public.assignment_items
  add column if not exists options     jsonb,
  add column if not exists category_id text,
  add column if not exists category_en text,
  add column if not exists category_ar text;

-- answer_ok: a new "in" rule; every older branch unchanged.
create or replace function public.answer_ok(p_correct jsonb, p_answer text)
 returns boolean
 language plpgsql
 immutable
 set search_path to 'public'
as $function$
declare
  v_num text := translate(btrim(coalesce(p_answer, '')),
                          '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹٫,',
                          '01234567890123456789..');
  v numeric;
begin
  if p_correct is null or jsonb_typeof(p_correct) <> 'object' then
    return true;
  end if;
  if jsonb_typeof(p_correct -> 'in') = 'array' then
    return jsonb_array_length(p_correct -> 'in') = 0
        or (p_correct -> 'in') ? btrim(coalesce(p_answer, ''));
  end if;
  if jsonb_typeof(p_correct -> 'eq') = 'string' then
    return lower(btrim(coalesce(p_answer, ''))) = lower(btrim(p_correct ->> 'eq'));
  end if;
  if jsonb_typeof(p_correct -> 'min') is distinct from 'number'
     and jsonb_typeof(p_correct -> 'max') is distinct from 'number' then
    return true;
  end if;
  if v_num !~ '^-?[0-9]+(\.[0-9]+)?$' then
    return false;
  end if;
  v := v_num::numeric;
  return (jsonb_typeof(p_correct -> 'min') is distinct from 'number' or v >= (p_correct ->> 'min')::numeric)
     and (jsonb_typeof(p_correct -> 'max') is distinct from 'number' or v <= (p_correct ->> 'max')::numeric);
end;
$function$;

-- A place's questions as a checklist gets them: only the kept categories (p_keep: an array of
-- category ids, anything else = all), questions without a (known) category first, then by
-- category order, then by their own order; each stamped with its category's id and names.
create or replace function private.place_items(p_items jsonb, p_categories jsonb, p_keep jsonb default null)
 returns jsonb
 language sql
 immutable
 set search_path to ''
as $function$
  with cats as (
    select distinct on (c ->> 'id')
           c ->> 'id' as id, c ->> 'name_en' as name_en, c ->> 'name_ar' as name_ar, x.ord
      from jsonb_array_elements(case when jsonb_typeof(p_categories) = 'array' then p_categories
                                     else '[]'::jsonb end) with ordinality as x(c, ord)
     where jsonb_typeof(c) = 'object' and nullif(c ->> 'id', '') is not null
     order by c ->> 'id', x.ord
  ), its as (
    select y.i, y.ord, c.id as cid, c.name_en, c.name_ar, c.ord as cord
      from jsonb_array_elements(case when jsonb_typeof(p_items) = 'array' then p_items
                                     else '[]'::jsonb end) with ordinality as y(i, ord)
      left join cats c on c.id = y.i ->> 'category_id'
  )
  select coalesce(jsonb_agg(
           case when cid is null then i - 'category_id' - 'category_en' - 'category_ar'
                else i || jsonb_build_object('category_id', cid, 'category_en', name_en,
                                             'category_ar', name_ar) end
           order by coalesce(cord, 0), ord), '[]'::jsonb)
    from its
   where cid is null
      or jsonb_typeof(p_keep) is distinct from 'array'
      or p_keep ? cid
$function$;

revoke all on function private.place_items(jsonb, jsonb, jsonb) from public;

-- create_assignment: also copies options and the category stamp. Body otherwise as in
-- 20261028123023_qr_places.sql.
create or replace function private.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_ids uuid[], p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid DEFAULT NULL::uuid, p_client_id uuid DEFAULT NULL::uuid, p_task_note text DEFAULT NULL::text, p_end_date date DEFAULT NULL::date)
 returns uuid
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_id uuid; v_site_ar text; v_site_en text; v_owner uuid; v_owner_name text;
  v_ids uuid[]; v_item jsonb; v_i int := 0;
begin
  if p_client_id is not null then
    select id into v_id from public.submissions where client_id = p_client_id;
    if v_id is not null then return v_id; end if;
  end if;

  select coalesce(array_agg(distinct x order by x), '{}') into v_ids
    from unnest(p_assignee_ids) as u(x) where x is not null;
  if cardinality(v_ids) = 0
     or exists (select 1 from unnest(v_ids) as u(x)
                 where not exists (select 1 from public.profiles p where p.id = u.x)) then
    raise exception 'Assignee not found';
  end if;
  if p_end_date is not null and p_scheduled_date is not null and p_end_date < p_scheduled_date then
    raise exception 'INVALID_END_DATE';
  end if;

  if cardinality(v_ids) = 1 then
    v_owner := v_ids[1];
    select name into v_owner_name from public.profiles where id = v_owner;
  end if;

  select name_ar, name_en into v_site_ar, v_site_en
    from public.sites where id = p_site_id;

  insert into public.submissions (
    template_id, template_title_ar, template_title_en,
    site_id, site_name_ar, site_name_en,
    inspector_id, inspector_name, assignee_ids,
    title_en, title_ar, source_template_id,
    scheduled_date, end_date, window_start, window_end,
    status, created_by, client_id, submitted_at, answers,
    task_note, qr_required
  ) values (
    p_source_template_id, p_title_ar, p_title_en,
    p_site_id, v_site_ar, v_site_en,
    v_owner, v_owner_name, v_ids,
    p_title_en, p_title_ar, p_source_template_id,
    p_scheduled_date, nullif(p_end_date, p_scheduled_date), p_window_start, p_window_end,
    'pending', auth.uid(), p_client_id, null, '[]'::jsonb,
    nullif(btrim(p_task_note), ''),
    -- Fixed at creation (QE/Q2): turning the switch on later never locks
    -- a checklist someone already has.
    coalesce((select t.qr_required from public.templates t where t.id = p_source_template_id), false)
  ) returning id into v_id;

  for v_item in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb))
  loop
    insert into public.assignment_items (
      assignment_id, template_item_id, text_en, text_ar,
      type, critical, requires_photo, sort_order, correct,
      options, category_id, category_en, category_ar
    ) values (
      v_id,
      v_item ->> 'id',
      coalesce(v_item ->> 'text_en', ''),
      coalesce(v_item ->> 'text_ar', ''),
      coalesce(v_item ->> 'type', 'yesno'),
      coalesce((v_item ->> 'critical')::bool, false),
      coalesce((v_item ->> 'requires_photo')::bool, false),
      v_i,
      case when jsonb_typeof(v_item -> 'correct') = 'object' then v_item -> 'correct' end,
      case when jsonb_typeof(v_item -> 'options') = 'array' then v_item -> 'options' end,
      nullif(v_item ->> 'category_id', ''),
      nullif(v_item ->> 'category_en', ''),
      nullif(v_item ->> 'category_ar', '')
    );
    v_i := v_i + 1;
  end loop;

  return v_id;
end $function$;

-- create_task_group: each place entry's "categories" picks what its checklist gets. Body
-- otherwise as in 20261112135440_place_periods_opens_at.sql.
create or replace function public.create_task_group(p_title_en text, p_title_ar text, p_places jsonb,
  p_assignee_ids uuid[], p_scheduled_date date, p_end_date date, p_task_note text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_group uuid; v_place record; v_new uuid; v_n int := 0;
begin
  perform private.require('checklists.create');
  perform private.check_assignees(p_assignee_ids);
  if nullif(btrim(p_title_en), '') is null then raise exception 'TITLE_REQUIRED'; end if;
  if jsonb_typeof(p_places) is distinct from 'array' or jsonb_array_length(p_places) = 0 then
    raise exception 'INVALID_PLACES';
  end if;
  if private.place_windows_overlap(p_places) then
    raise exception 'PLACE_WINDOW_OVERLAP';
  end if;

  insert into public.task_groups (title_en, title_ar, created_by)
  values (btrim(p_title_en), nullif(btrim(p_title_ar), ''), auth.uid())
  returning id into v_group;

  for v_place in
    select t.id, t.title_en, t.title_ar, t.site_id,
           private.place_items(t.items, t.categories, e.p -> 'categories') as items,
           jsonb_typeof(t.items) = 'array' and jsonb_array_length(t.items) > 0 as had_items,
           nullif(e.p ->> 'window_start', '')::time as ws,
           nullif(e.p ->> 'window_end', '')::time   as we
      from jsonb_array_elements(p_places) with ordinality as e(p, ord)
      join public.templates t on t.id::text = e.p ->> 'template_id'
     order by e.ord
  loop
    -- Every category unticked on a place that has questions: nothing left to check.
    if v_place.had_items and jsonb_array_length(v_place.items) = 0 then
      raise exception 'NO_ITEMS';
    end if;
    v_new := private.create_assignment(
      v_place.title_en, v_place.title_ar, v_place.site_id, p_assignee_ids,
      p_scheduled_date, v_place.ws, v_place.we, v_place.items, v_place.id, null::uuid,
      p_task_note, p_end_date);
    update public.submissions set task_group_id = v_group, group_position = v_n + 1
     where id = v_new;
    v_n := v_n + 1;
  end loop;

  if v_n <> jsonb_array_length(p_places) then raise exception 'Place not found'; end if;
  return v_group;
end $$;

-- schedule_rounds: each round place entry's "categories" picks what its checklist gets; a place
-- left with no questions is skipped, as an empty place always was. Body otherwise as in
-- 20261112135440_place_periods_opens_at.sql.
create or replace function public.schedule_rounds(p_plan jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_cell jsonb; v_rt uuid; v_date date; v_ids uuid[]; v_name text;
  v_round uuid; v_place record; v_new uuid; v_n int;
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_created int := 0; v_moved int := 0; v_removed int := 0; v_kept int := 0; v_skipped int := 0;
begin
  perform private.require('planner.create');
  if jsonb_typeof(p_plan) is distinct from 'array' then
    raise exception 'INVALID_PLAN';
  end if;

  for v_cell in select value from jsonb_array_elements(p_plan)
  loop
    v_rt   := nullif(v_cell ->> 'round_template_id', '')::uuid;
    v_date := nullif(v_cell ->> 'date', '')::date;
    select coalesce(array_agg(distinct x order by x), '{}') into v_ids
      from (select nullif(e, '')::uuid as x
              from jsonb_array_elements_text(
                     case when jsonb_typeof(v_cell -> 'assignee_ids') = 'array' then v_cell -> 'assignee_ids'
                          else jsonb_build_array(v_cell ->> 'assignee_id') end) as e) s
     where x is not null;

    if v_rt is null or v_date is null then raise exception 'INVALID_PLAN'; end if;
    if v_date < v_today then raise exception 'PAST_DATE'; end if;

    if cardinality(v_ids) = 0 then
      select id into v_round from public.rounds
       where round_template_id = v_rt and scheduled_date = v_date
       for update;
      continue when v_round is null;

      delete from public.submissions s
       where s.round_id = v_round and s.status = 'pending'
         and not exists (select 1 from public.assignment_items i
                          where i.assignment_id = s.id
                            and (i.status <> 'pending' or cardinality(i.photo_paths) > 0));
      get diagnostics v_n = row_count;
      v_removed := v_removed + v_n;

      select count(*) into v_n from public.submissions where round_id = v_round;
      v_kept := v_kept + v_n;
      if v_n = 0 then
        delete from public.rounds where id = v_round;
      else
        update public.rounds set assignee_id = null, assignee_ids = '{}' where id = v_round;
      end if;
      continue;
    end if;

    -- was: active cleaners or inspectors, the two roles that hold staff_app.view
    perform private.check_assignees(v_ids);
    v_name := case when cardinality(v_ids) = 1
                   then (select name from public.profiles where id = v_ids[1]) end;

    insert into public.rounds (round_template_id, scheduled_date, assignee_id, assignee_ids, created_by)
    values (v_rt, v_date, v_ids[1], v_ids, auth.uid())
    on conflict (round_template_id, scheduled_date)
      do update set assignee_id = excluded.assignee_id, assignee_ids = excluded.assignee_ids
    returning id into v_round;

    update public.submissions s
       set assignee_ids   = v_ids,
           inspector_id   = case when cardinality(v_ids) = 1 then v_ids[1] end,
           inspector_name = v_name
     where s.round_id = v_round
       and s.assignee_ids is distinct from v_ids
       and s.status = 'pending'
       and not exists (select 1 from public.assignment_items i
                        where i.assignment_id = s.id
                          and (i.status <> 'pending' or cardinality(i.photo_paths) > 0));
    get diagnostics v_n = row_count;
    v_moved := v_moved + v_n;

    select count(*) into v_n from public.submissions
     where round_id = v_round and assignee_ids is distinct from v_ids;
    v_kept := v_kept + v_n;

    for v_place in
      select t.id, t.title_en, t.title_ar, t.site_id,
             private.place_items(t.items, t.categories, e.p -> 'categories') as items, e.ord,
             row_number() over (partition by t.id order by e.ord) as occurrence,
             nullif(e.p ->> 'window_start', '')::time as ws,
             nullif(e.p ->> 'window_end', '')::time   as we
        from public.round_templates rt
       cross join lateral jsonb_array_elements(rt.places) with ordinality as e(p, ord)
        join public.templates t on t.id::text = e.p ->> 'template_id'
       where rt.id = v_rt
       order by e.ord
    loop
      -- The round already has this many checklists of the place: this entry exists.
      continue when v_place.occurrence <= (select count(*) from public.submissions s
                                            where s.round_id = v_round
                                              and s.source_template_id = v_place.id);
      if v_place.site_id is null or v_place.ws is null or v_place.we is null
         or jsonb_array_length(v_place.items) = 0 then
        v_skipped := v_skipped + 1;
        continue;
      end if;

      v_new := private.create_assignment(
        v_place.title_en, v_place.title_ar, v_place.site_id, v_ids,
        v_date, v_place.ws, v_place.we, v_place.items, v_place.id, null::uuid);
      update public.submissions set round_id = v_round, group_position = v_place.ord
       where id = v_new;
      v_created := v_created + 1;
    end loop;
  end loop;

  return jsonb_build_object('created', v_created, 'moved', v_moved, 'removed', v_removed,
                            'kept', v_kept, 'skipped', v_skipped);
end $function$;
