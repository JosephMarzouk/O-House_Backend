-- =====================================================================
-- Pilot tickets, 26 Nov: question comments, platform access, delete
-- checklists / round templates / users, 3-month evidence retention
--
-- Plan of record: PLAN.md -> "Pilot tickets, 26 Nov". Decisions in brief:
--
-- 1. Question comments. assignment_items.note already exists and travels
--    with the answer (mark_item_done). Now: at most 500 characters
--    (NOTE_TOO_LONG), and an empty or blank note clears it (it used to keep
--    the old one, so a comment could never be removed). The app sends the
--    note only together with the answer: a note on its own would re-judge
--    the item.
-- 2. Platform access. profiles.platform_access: portal / app / both. Both it
--    and the role must allow a sign-in (the API checks it at login, refresh
--    and on its 60 s profile re-read). Back-filled from each user's role:
--    portal.view + staff_app.view -> both, only portal.view -> portal, only
--    staff_app.view -> app, neither -> both. set_user_access() changes it,
--    under the same rules as assign_role (can_manage_user).
-- 3. Delete a checklist (checklists.delete, in scope or its creator): a soft
--    delete (deleted_at / deleted_by) of a checklist never submitted
--    (pending or in progress, never sent back). A multi-place task's other
--    unsubmitted places go with it. Hidden by submissions_select and by
--    assignments_v itself (which security-definer readers such as
--    enqueue_due_notifications use); the write functions refuse it
--    (claim_assignment -> ASSIGNMENT_DELETED). Its queued pushes are dropped.
-- 4. Delete a round template (planner.delete): soft delete; its checklists
--    dated today or later that nobody touched go too; past ones stay.
--    schedule_rounds refuses a deleted template (ROUND_DELETED).
-- 5. Delete a user: users.delete, held only by the locked Admin role and
--    refused by save_role for any other role (NOT_GRANTABLE). Soft delete:
--    inactive, deleted_at, phone freed, logins / refresh tokens / device
--    tokens removed, their never-submitted checklists deleted (or they leave
--    a shared one), they leave future planner rounds, their reports lose the
--    manager link. Not yourself (OWN_ACCOUNT), never the last Admin
--    (LAST_ADMIN), and the caller types the name (NAME_MISMATCH).
--    delete_user_preview() gives the counts for the dialog. Deleted users
--    are left out of admin_staff_list (it now also returns platform_access).
-- 6. Evidence retention (the API's nightly job, service role only):
--    claim_media_purge() lists photos/videos of finished checklists
--    (approved, deleted, or never submitted and past their date) whose date
--    (completed, else scheduled) is over 90 days ago, plus bucket objects
--    nobody references that are over 7 days old. Signatures are never
--    expired. finish_media_purge() drops the paths from photo_paths, stamps
--    assignment_items.media_purged_at (screens say "removed after 3 months")
--    and logs to private.media_purge_log. purge_housekeeping() drops pushes
--    done over 90 days ago and refresh tokens dead for over 30 days.
--    claim_job_run() lets only one API run a job per day. The bucket's file
--    limit goes from 50 MB to 5 MB. media_storage_bytes() feeds the
--    portal's 800 MB warning (club_settings.view).
-- =====================================================================

-- ---------------------------------------------------------------- columns

alter table public.profiles
  add column platform_access text not null default 'both'
    constraint profiles_platform_access_check check (platform_access in ('portal', 'app', 'both')),
  add column deleted_at timestamptz,
  add column deleted_by uuid;

update public.profiles p
   set platform_access = case
         when x.portal and x.app then 'both'
         when x.portal           then 'portal'
         when x.app              then 'app'
         else 'both' end
  from (select pr.id,
               exists (select 1 from public.role_permissions rp
                        where rp.role_id = pr.role_id and rp.permission_key = 'portal.view')    as portal,
               exists (select 1 from public.role_permissions rp
                        where rp.role_id = pr.role_id and rp.permission_key = 'staff_app.view') as app
          from public.profiles pr) x
 where x.id = p.id;

grant select (platform_access, deleted_at) on table public.profiles to authenticated;

alter table public.submissions
  add column deleted_at timestamptz,
  add column deleted_by uuid;

alter table public.round_templates
  add column deleted_at timestamptz,
  add column deleted_by uuid;

alter table public.assignment_items
  add column media_purged_at timestamptz;

alter table public.submission_events drop constraint submission_events_event_check;
alter table public.submission_events add constraint submission_events_event_check
  check (event = any (array['created', 'claimed', 'reassigned', 'started', 'submitted', 'follow_up',
                            'sent_back', 'approved', 'extended', 'deleted']));

-- ------------------------------------------------- deleted checklists hidden

alter policy submissions_select on public.submissions using (
  deleted_at is null
  and ((inspector_id = (select auth.uid()))
       or ((select auth.uid()) = any (assignee_ids))
       or (created_by = (select auth.uid()))
       or ((select public.has_permission('checklists.view'))
           and (((select (private.my_role()).scope) = 'all')
                or private.can_see_submission(inspector_id, assignee_ids, template_id, source_template_id)))));

-- Same columns, same order; WHERE added, group counts skip deleted rows.
create or replace view public.assignments_v with (security_invoker = on) as
 SELECT a.id,
    a.template_id,
    a.template_title_ar,
    a.template_title_en,
    a.site_id,
    a.site_name_ar,
    a.site_name_en,
    a.inspector_id,
    a.inspector_name,
    a.answers,
    a.signature_url,
    a.score,
    a.submitted_at,
    a.created_by,
    a.created_at,
    a.title_en,
    a.title_ar,
    a.source_template_id,
    a.scheduled_date,
    a.window_start,
    a.window_end,
    a.status,
    a.reviewed_by,
    a.reviewed_at,
    a.review_note,
    a.client_id,
    a.extended_until,
    a.extended_by,
    a.extended_at,
    a.extension_note,
    a.completed_at,
    a.late_sync,
    a.round_id,
    COALESCE(a.extended_until, ((COALESCE(a.end_date, a.scheduled_date) +
        CASE
            WHEN a.window_end < a.window_start THEN 1
            ELSE 0
        END + a.window_end) AT TIME ZONE 'Africa/Cairo'::text)) AS deadline,
        CASE
            WHEN a.status = ANY (ARRAY['submitted'::text, 'approved'::text, 'rejected'::text, 'follow_up'::text]) THEN a.status
            WHEN a.scheduled_date IS NULL OR a.window_end IS NULL THEN a.status
            WHEN now() > COALESCE(a.extended_until, ((COALESCE(a.end_date, a.scheduled_date) +
            CASE
                WHEN a.window_end < a.window_start THEN 1
                ELSE 0
            END + a.window_end) AT TIME ZONE 'Africa/Cairo'::text)) THEN 'expired'::text
            ELSE a.status
        END AS effective_status,
    a.extended_until IS NOT NULL AS was_extended,
    rt.title_en AS round_title_en,
    rt.title_ar AS round_title_ar,
    a.task_note,
    a.submit_note,
    a.end_date,
    a.assignee_ids,
    ARRAY( SELECT p.name
           FROM unnest(a.assignee_ids) WITH ORDINALITY u(id, n)
             JOIN profiles p ON p.id = u.id
          ORDER BY u.n) AS assignee_names,
    a.qr_required,
    COALESCE(a.round_id, a.task_group_id) AS group_id,
    COALESCE(rt.title_en, tg.title_en) AS group_title_en,
    COALESCE(rt.title_ar, tg.title_ar) AS group_title_ar,
        CASE
            WHEN a.round_id IS NOT NULL THEN ( SELECT count(*)::integer AS count
               FROM submissions g
              WHERE g.round_id = a.round_id AND g.deleted_at IS NULL)
            WHEN a.task_group_id IS NOT NULL THEN ( SELECT count(*)::integer AS count
               FROM submissions g
              WHERE g.task_group_id = a.task_group_id AND g.deleted_at IS NULL)
            ELSE 1
        END AS group_size,
        CASE
            WHEN a.qr_required THEN private.place_qr_hash(a.source_template_id)
            ELSE NULL::text
        END AS qr_hash,
    (EXISTS ( SELECT 1
           FROM place_scans ps
          WHERE ps.assignment_id = a.id AND (ps.kind = ANY (ARRAY['scan'::text, 'unlock'::text])))) AS unlocked,
    COALESCE(a.group_position::integer, ( SELECT e.ord::integer AS ord
           FROM jsonb_array_elements(rt.places) WITH ORDINALITY e(p, ord)
          WHERE (e.p ->> 'template_id'::text) = a.source_template_id::text
         LIMIT 1)) AS group_position,
    ((a.scheduled_date + a.window_start) AT TIME ZONE 'Africa/Cairo'::text) AS opens_at
   FROM submissions a
     LEFT JOIN rounds r ON r.id = a.round_id
     LEFT JOIN round_templates rt ON rt.id = r.round_template_id
     LEFT JOIN task_groups tg ON tg.id = a.task_group_id
  WHERE a.deleted_at IS NULL;

-- The write functions (mark_item_done, attach_item_photo, submit, scan) all
-- start here.
create or replace function private.claim_assignment(p_assignment_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v_owner uuid; v_owner_name text;
begin
  if exists (select 1 from public.submissions
              where id = p_assignment_id and deleted_at is not null) then
    raise exception 'ASSIGNMENT_DELETED';
  end if;
  if not exists (select 1 from public.submissions
                  where id = p_assignment_id and auth.uid() = any (assignee_ids)) then
    raise exception 'Not authorized';
  end if;

  update public.submissions
     set inspector_id   = auth.uid(),
         inspector_name = (select name from public.profiles where id = auth.uid())
   where id = p_assignment_id and inspector_id is null;

  select inspector_id, inspector_name into v_owner, v_owner_name
    from public.submissions where id = p_assignment_id;
  if v_owner is distinct from auth.uid() then
    raise exception 'ASSIGNMENT_TAKEN: %', coalesce(v_owner_name, '');
  end if;
end $$;

-- --------------------------------------------------------- question comments

create or replace function public.mark_item_done(p_item_id uuid, p_note text default null, p_answer text default null)
returns void language plpgsql security definer set search_path = 'public' as $$
declare
  v_assignment uuid; v_status text; v_correct jsonb; v_ok boolean;
  v_answer text := nullif(btrim(p_answer), '');
begin
  if p_note is not null and char_length(btrim(p_note)) > 500 then
    raise exception 'NOTE_TOO_LONG';
  end if;

  select i.assignment_id, s.status, i.correct
    into v_assignment, v_status, v_correct
  from public.assignment_items i
  join public.submissions s on s.id = i.assignment_id
  where i.id = p_item_id;

  if v_assignment is null then raise exception 'Item not found'; end if;
  perform private.claim_assignment(v_assignment);
  if v_status in ('submitted', 'approved') then raise exception 'Assignment is closed'; end if;

  v_ok := coalesce(public.answer_ok(v_correct, v_answer), false);

  update public.assignment_items
     set status         = case when v_ok then 'done' else 'follow_up' end,
         done_at        = case when v_ok then now() end,
         -- null: keep the note; blank: clear it.
         note           = case when p_note is null then note else nullif(btrim(p_note), '') end,
         reject_note    = null,
         answer         = coalesce(v_answer, answer),
         flagged_answer = case when v_ok then flagged_answer else coalesce(flagged_answer, v_answer) end,
         flagged_at     = case when v_ok then flagged_at     else coalesce(flagged_at, now()) end
   where id = p_item_id;

  update public.submissions set status = 'in_progress'
   where id = v_assignment and status = 'pending';
end $$;

-- ------------------------------------------------------------ delete checklists

create or replace function public.delete_assignment(p_assignment_id uuid)
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_s   public.submissions;
  v_ids uuid[];
begin
  perform private.require('checklists.delete');

  select * into v_s from public.submissions where id = p_assignment_id for update;
  if not found or v_s.deleted_at is not null then raise exception 'NOT_FOUND'; end if;
  if v_s.created_by is distinct from auth.uid() then
    perform private.require_in_scope(p_assignment_id);
  end if;
  -- Never submitted: pending or in progress, and never sent back.
  if v_s.status not in ('pending', 'in_progress') or v_s.reviewed_at is not null then
    raise exception 'ALREADY_SUBMITTED';
  end if;

  if v_s.task_group_id is not null then
    -- A multi-place task goes as one; places already submitted stay.
    select array_agg(id) into v_ids
      from public.submissions
     where task_group_id = v_s.task_group_id
       and deleted_at is null
       and status in ('pending', 'in_progress')
       and reviewed_at is null;
  else
    v_ids := array[p_assignment_id];
  end if;

  update public.submissions
     set deleted_at = now(), deleted_by = auth.uid()
   where id = any (v_ids);
  delete from public.notifications where assignment_id = any (v_ids) and status = 'queued';
  insert into public.submission_events (submission_id, event, actor_id)
  select unnest(v_ids), 'deleted', auth.uid();

  return cardinality(v_ids);
end $$;

revoke all on function public.delete_assignment(uuid) from public, anon;
grant execute on function public.delete_assignment(uuid) to authenticated;

-- Untouched = still pending, no answer or photo on any item (the same test
-- schedule_rounds uses before it moves or removes a planner checklist).
create or replace function public.delete_round_template(p_template_id uuid)
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_ids   uuid[];
begin
  perform private.require('planner.delete');

  perform 1 from public.round_templates
   where id = p_template_id and deleted_at is null
   for update;
  if not found then raise exception 'NOT_FOUND'; end if;

  update public.round_templates
     set deleted_at = now(), deleted_by = auth.uid(), active = false
   where id = p_template_id;

  select coalesce(array_agg(s.id), '{}') into v_ids
    from public.submissions s
    join public.rounds r on r.id = s.round_id
   where r.round_template_id = p_template_id
     and s.deleted_at is null
     and s.scheduled_date >= v_today
     and s.status = 'pending'
     and not exists (select 1 from public.assignment_items i
                      where i.assignment_id = s.id
                        and (i.status <> 'pending' or cardinality(i.photo_paths) > 0));

  update public.submissions
     set deleted_at = now(), deleted_by = auth.uid()
   where id = any (v_ids);
  delete from public.notifications where assignment_id = any (v_ids) and status = 'queued';
  insert into public.submission_events (submission_id, event, actor_id)
  select unnest(v_ids), 'deleted', auth.uid();

  return cardinality(v_ids);
end $$;

revoke all on function public.delete_round_template(uuid) from public, anon;
grant execute on function public.delete_round_template(uuid) to authenticated;

-- schedule_rounds: refuse a deleted template; never move a deleted checklist.
create or replace function public.schedule_rounds(p_plan jsonb)
returns jsonb language plpgsql security definer set search_path = 'public' as $$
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
    if exists (select 1 from public.round_templates where id = v_rt and deleted_at is not null) then
      raise exception 'ROUND_DELETED';
    end if;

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
       and s.deleted_at is null
       and s.assignee_ids is distinct from v_ids
       and s.status = 'pending'
       and not exists (select 1 from public.assignment_items i
                        where i.assignment_id = s.id
                          and (i.status <> 'pending' or cardinality(i.photo_paths) > 0));
    get diagnostics v_n = row_count;
    v_moved := v_moved + v_n;

    select count(*) into v_n from public.submissions
     where round_id = v_round and deleted_at is null and assignee_ids is distinct from v_ids;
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
      -- The round already has this many checklists of the place: this entry
      -- exists. Deleted ones count too, so a deleted checklist stays deleted.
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
end $$;

-- ---------------------------------------------------------- platform access

create or replace function public.set_user_access(p_user_id uuid, p_access text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_old text;
begin
  if public.can_manage_user(p_user_id) is not true then
    raise exception 'FORBIDDEN: permission denied (users.edit)';
  end if;
  if p_access is null or p_access not in ('portal', 'app', 'both') then
    raise exception 'INVALID_ACCESS';
  end if;

  select platform_access into v_old from public.profiles
   where id = p_user_id and deleted_at is null for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if v_old = p_access then return; end if;

  update public.profiles set platform_access = p_access where id = p_user_id;
  insert into public.role_audit (actor, action, target_user, before, after)
  values (auth.uid(), 'set_access', p_user_id,
          jsonb_build_object('platform_access', v_old), jsonb_build_object('platform_access', p_access));
end $$;

revoke all on function public.set_user_access(uuid, text) from public, anon;
grant execute on function public.set_user_access(uuid, text) to authenticated;

-- ---------------------------------------------------------------- delete users

insert into public.permissions (key, section, module, action, label_en, label_ar, sort)
values ('users.delete', 'staff', 'users', 'delete',
        'Delete users (built-in Admin only)', 'حذف المستخدمين (للمسؤول الأساسي فقط)', 240)
on conflict (key) do nothing;

insert into public.role_permissions (role_id, permission_key)
select r.id, 'users.delete' from public.roles r where r.key = 'admin' and r.locked
on conflict do nothing;

-- save_role: as before, plus users.delete is never given to a role (the
-- Admin role is locked, so it never comes through here).
create or replace function private.save_role(p_role_id uuid, p_name_en text, p_name_ar text, p_scope text,
                                             p_permissions text[], p_department_ids uuid[],
                                             p_assignable_role_ids uuid[])
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_me      public.roles := private.my_role();
  v_role    public.roles;
  v_before  jsonb;
  v_name_en text   := btrim(p_name_en);
  v_name_ar text   := btrim(p_name_ar);
  v_perms   text[] := array(select distinct x from unnest(p_permissions) x where x is not null);
  v_depts   uuid[] := array(select distinct x from unnest(p_department_ids) x where x is not null);
  v_assign  uuid[] := array(select distinct x from unnest(p_assignable_role_ids) x where x is not null);
begin
  -- `is not true`, never `not (...)`: a NULL must refuse, not pass.
  if (public.has_permission(case when p_role_id is null then 'roles.create' else 'roles.edit' end)
      and v_me.scope = 'all') is not true then
    raise exception 'FORBIDDEN: permission denied (roles)';
  end if;

  if p_role_id is not null then
    select * into v_role from public.roles where id = p_role_id for update;
    if not found then raise exception 'NOT_FOUND'; end if;
    if v_role.locked then raise exception 'ROLE_LOCKED'; end if;
    if v_role.id = v_me.id then raise exception 'OWN_ROLE'; end if;
    v_before := private.role_snapshot(p_role_id);
  end if;

  if coalesce(v_name_en, '') = '' or coalesce(v_name_ar, '') = '' then
    raise exception 'NAME_REQUIRED';
  end if;
  if exists (select 1 from public.roles
              where lower(name_en) = lower(v_name_en) and id is distinct from p_role_id) then
    raise exception 'NAME_TAKEN';
  end if;
  if p_scope is null or p_scope not in ('own', 'team', 'departments', 'all') then
    raise exception 'INVALID_SCOPE';
  end if;
  if (p_scope = 'departments') <> (cardinality(v_depts) > 0) then
    raise exception 'DEPARTMENTS_REQUIRED';  -- given iff scope = 'departments'
  end if;
  if 'users.delete' = any (v_perms) then
    raise exception 'NOT_GRANTABLE';  -- the built-in Admin role's alone
  end if;
  -- No escalation: nothing the caller doesn't hold, no one the caller can't
  -- assign (which also keeps the Admin role out of every assignable list).
  -- staff_app.view is a trait, not a power: anyone managing roles may give it.
  -- A listed role MAY be stronger than the role being saved: ticking it is
  -- the permission to create it.
  if exists (select 1 from unnest(v_perms) k
              where k <> 'staff_app.view' and not public.has_permission(k))
     or (v_assign <@ private.assignable_role_ids()) is not true then
    raise exception 'NOT_A_SUBSET';
  end if;

  if p_role_id is null then
    insert into public.roles (name_en, name_ar, scope)
    values (v_name_en, v_name_ar, p_scope)
    returning * into v_role;
  else
    update public.roles
       set name_en = v_name_en, name_ar = v_name_ar, scope = p_scope, updated_at = now()
     where id = p_role_id
    returning * into v_role;
    delete from public.role_permissions where role_id = v_role.id;
    delete from public.role_departments where role_id = v_role.id;
    delete from public.role_assignable  where role_id = v_role.id;
  end if;

  insert into public.role_permissions (role_id, permission_key) select v_role.id, unnest(v_perms);
  insert into public.role_departments (role_id, department_id)  select v_role.id, unnest(v_depts);
  insert into public.role_assignable (role_id, assignable_role_id) select v_role.id, unnest(v_assign);

  insert into public.role_audit (actor, action, role_id, before, after)
  values (auth.uid(), case when p_role_id is null then 'create_role' else 'update_role' end,
          v_role.id, v_before, private.role_snapshot(v_role.id));
  return v_role.id;
end $$;

-- A user's never-submitted checklists: the ones delete_user deletes (sole
-- assignee) or leaves (shared).
create or replace function private.user_open_checklists(p_user_id uuid)
returns table (id uuid, shared boolean) language sql stable security definer set search_path = '' as $$
  select s.id, cardinality(s.assignee_ids) > 1
    from public.submissions s
   where p_user_id = any (s.assignee_ids)
     and s.deleted_at is null
     and s.status in ('pending', 'in_progress')
     and s.reviewed_at is null
$$;
revoke all on function private.user_open_checklists(uuid) from public, anon, authenticated;

create or replace function public.delete_user_preview(p_user_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Africa/Cairo')::date;
begin
  perform private.require('users.delete');
  if not exists (select 1 from public.profiles where id = p_user_id and deleted_at is null) then
    raise exception 'NOT_FOUND';
  end if;
  return jsonb_build_object(
    'checklists', (select count(*) from private.user_open_checklists(p_user_id) c where not c.shared),
    'shared',     (select count(*) from private.user_open_checklists(p_user_id) c where c.shared),
    'rounds',     (select count(*) from public.rounds r
                    where p_user_id = any (r.assignee_ids) and r.scheduled_date >= v_today),
    'reports',    (select count(*) from public.profiles p
                    where p.manager_id = p_user_id and p.deleted_at is null));
end $$;

revoke all on function public.delete_user_preview(uuid) from public, anon;
grant execute on function public.delete_user_preview(uuid) to authenticated;

create or replace function public.delete_user(p_user_id uuid, p_confirm_name text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_today date := (now() at time zone 'Africa/Cairo')::date;
  v_user  public.profiles;
  v_admin boolean;
  v_doomed uuid[];
begin
  perform private.require('users.delete');
  if p_user_id = auth.uid() then raise exception 'OWN_ACCOUNT'; end if;

  select * into v_user from public.profiles where id = p_user_id and deleted_at is null for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if lower(btrim(coalesce(p_confirm_name, ''))) <> lower(btrim(v_user.name)) then
    raise exception 'NAME_MISMATCH';
  end if;

  select r.key = 'admin' and r.locked into v_admin from public.roles r where r.id = v_user.role_id;
  if coalesce(v_admin, false) and not exists (
       select 1 from public.profiles p join public.roles r on r.id = p.role_id
        where r.key = 'admin' and r.locked and p.active and p.deleted_at is null and p.id <> p_user_id) then
    raise exception 'LAST_ADMIN';
  end if;

  -- Never-submitted checklists: gone if theirs alone, left if shared.
  select coalesce(array_agg(c.id), '{}') into v_doomed
    from private.user_open_checklists(p_user_id) c where not c.shared;
  update public.submissions
     set deleted_at = now(), deleted_by = auth.uid()
   where id = any (v_doomed);
  delete from public.notifications where assignment_id = any (v_doomed) and status = 'queued';
  insert into public.submission_events (submission_id, event, actor_id)
  select unnest(v_doomed), 'deleted', auth.uid();

  update public.submissions s
     set assignee_ids   = array_remove(s.assignee_ids, p_user_id),
         inspector_id   = case when s.inspector_id = p_user_id then null else s.inspector_id end,
         inspector_name = case when s.inspector_id = p_user_id then '' else s.inspector_name end
   where s.id in (select c.id from private.user_open_checklists(p_user_id) c where c.shared);

  update public.rounds r
     set assignee_ids = array_remove(r.assignee_ids, p_user_id),
         assignee_id  = case when r.assignee_id = p_user_id
                             then (array_remove(r.assignee_ids, p_user_id))[1] else r.assignee_id end
   where p_user_id = any (r.assignee_ids) and r.scheduled_date >= v_today;

  update public.profiles set manager_id = null where manager_id = p_user_id;

  delete from public.notifications where recipient_id = p_user_id and status = 'queued';
  delete from public.user_logins    where user_id = p_user_id;
  delete from public.refresh_tokens where user_id = p_user_id;
  delete from public.device_tokens  where user_id = p_user_id;

  update public.profiles
     set active = false, deleted_at = now(), deleted_by = auth.uid(), phone = null
   where id = p_user_id;

  insert into public.role_audit (actor, action, role_id, target_user, before)
  values (auth.uid(), 'delete_user', v_user.role_id, p_user_id,
          jsonb_build_object('name', v_user.name, 'role_id', v_user.role_id,
                             'checklists_deleted', cardinality(v_doomed)));
end $$;

revoke all on function public.delete_user(uuid, text) from public, anon;
grant execute on function public.delete_user(uuid, text) to authenticated;

-- The Users screen: deleted users left out; platform_access added.
drop function public.admin_staff_list();
create function public.admin_staff_list()
returns table (id uuid, name text, email text, phone text, role text, department_id uuid, manager_id uuid,
               active boolean, must_change_password boolean, platform_access text)
language plpgsql stable security definer set search_path = 'public' as $$
declare
  v_phones boolean := public.has_permission('phones.view');
begin
  perform private.require('users.view');

  return query
    select p.id, p.name, p.email,
           case when v_phones then p.phone end,
           p.role, p.department_id, p.manager_id, p.active, p.must_change_password, p.platform_access
      from public.profiles p
     where private.can_see_staff(p.id)
       and p.deleted_at is null
     order by p.role, p.name;
end;
$$;
revoke all on function public.admin_staff_list() from public, anon;
grant execute on function public.admin_staff_list() to authenticated, service_role;

-- ------------------------------------------------------------ evidence retention

create table private.media_purge_log (
  id        bigint generated always as identity primary key,
  path      text not null,
  bytes     bigint,
  reason    text not null check (reason in ('expired', 'orphan')),
  purged_at timestamptz not null default now()
);
revoke all on private.media_purge_log from public, anon, authenticated;

create table private.job_runs (
  job      text not null,
  run_date date not null,
  ran_at   timestamptz not null default now(),
  primary key (job, run_date)
);
revoke all on private.job_runs from public, anon, authenticated;

-- One API per job per Cairo day: the first to insert wins.
create or replace function public.claim_job_run(p_job text, p_day date)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  insert into private.job_runs (job, run_date) values (p_job, p_day) on conflict do nothing;
  return found;
end $$;
revoke all on function public.claim_job_run(text, date) from public, anon, authenticated;
grant execute on function public.claim_job_run(text, date) to service_role;

-- Paths to remove now. Expired: a finished checklist's photos and videos (not
-- its signature) whose date is over 90 days ago. Finished = approved,
-- deleted, or never submitted (pending / in progress, never sent back) and
-- past any extension. Orphan: a bucket object over 7 days old that no row
-- points at (a phone may upload before its checklist arrives).
create or replace function public.claim_media_purge(p_limit integer default 200)
returns table (path text, bytes bigint, reason text)
language plpgsql stable security definer set search_path = '' as $$
declare
  v_cutoff date := (now() at time zone 'Africa/Cairo')::date - 90;
  -- O House's pilot backups point at files too; other clubs never had them.
  v_backups text := case when to_regclass('private.pilot_backup_assignment_items') is not null
                          and to_regclass('private.pilot_backup_submissions') is not null
    then ' union select unnest(photo_paths) from private.pilot_backup_assignment_items'
      || ' union select signature_url from private.pilot_backup_submissions where signature_url is not null'
    else '' end;
begin
  return query execute $q$
  with expired as (
    select x.p as path, 'expired'::text as reason
      from public.assignment_items i
      join public.submissions s on s.id = i.assignment_id
     cross join lateral unnest(i.photo_paths) x(p)
     where cardinality(i.photo_paths) > 0
       and coalesce((s.completed_at at time zone 'Africa/Cairo')::date, s.end_date, s.scheduled_date,
                    (s.created_at at time zone 'Africa/Cairo')::date) < $1
       and (s.deleted_at is not null
            or s.status = 'approved'
            or (s.status in ('pending', 'in_progress') and s.reviewed_at is null
                and coalesce(s.extended_until, now()) <= now()))
  ),
  referenced as (
    select unnest(photo_paths) as p from public.assignment_items
    union select signature_url from public.submissions where signature_url is not null
    $q$ || v_backups || $q$
  ),
  orphans as (
    select o.name as path, 'orphan'::text as reason
      from storage.objects o
     where o.bucket_id = 'checklist-media'
       and o.created_at < now() - interval '7 days'
       and not exists (select 1 from referenced r where r.p = o.name)
  ),
  todo as (select * from expired union all select * from orphans)
  select t.path, (o.metadata ->> 'size')::bigint, t.reason
    from todo t
    left join storage.objects o on o.bucket_id = 'checklist-media' and o.name = t.path
   order by t.reason, t.path
   limit $2
  $q$ using v_cutoff, greatest(coalesce(p_limit, 200), 1);
end $$;
revoke all on function public.claim_media_purge(integer) from public, anon, authenticated;
grant execute on function public.claim_media_purge(integer) to service_role;

-- After the API removed the files: drop the paths from their items, mark the
-- items, log. p_items: [{path, bytes, reason}].
create or replace function public.finish_media_purge(p_items jsonb)
returns integer language plpgsql security definer set search_path = '' as $$
declare v_paths text[];
begin
  select coalesce(array_agg(e ->> 'path'), '{}') into v_paths
    from jsonb_array_elements(coalesce(p_items, '[]')) e
   where e ->> 'path' is not null;

  update public.assignment_items i
     set photo_paths     = array(select x from unnest(i.photo_paths) x where not (x = any (v_paths))),
         media_purged_at = now()
   where i.photo_paths && v_paths;

  insert into private.media_purge_log (path, bytes, reason)
  select e ->> 'path', (e ->> 'bytes')::bigint, coalesce(e ->> 'reason', 'expired')
    from jsonb_array_elements(coalesce(p_items, '[]')) e
   where e ->> 'path' is not null;

  return cardinality(v_paths);
end $$;
revoke all on function public.finish_media_purge(jsonb) from public, anon, authenticated;
grant execute on function public.finish_media_purge(jsonb) to service_role;

create or replace function public.purge_housekeeping()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_pushes int; v_tokens int;
begin
  delete from public.notifications
   where status in ('sent', 'skipped', 'failed')
     and coalesce(sent_at, created_at) < now() - interval '90 days';
  get diagnostics v_pushes = row_count;

  delete from public.refresh_tokens
   where coalesce(revoked_at, expires_at) < now() - interval '30 days';
  get diagnostics v_tokens = row_count;

  return jsonb_build_object('notifications', v_pushes, 'refresh_tokens', v_tokens);
end $$;
revoke all on function public.purge_housekeeping() from public, anon, authenticated;
grant execute on function public.purge_housekeeping() to service_role;

create or replace function public.media_storage_bytes()
returns bigint language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require('club_settings.view');
  return (select coalesce(sum((metadata ->> 'size')::bigint), 0)
            from storage.objects where bucket_id = 'checklist-media');
end $$;
revoke all on function public.media_storage_bytes() from public, anon;
grant execute on function public.media_storage_bytes() to authenticated;

update storage.buckets set file_size_limit = 5242880 where id = 'checklist-media';
