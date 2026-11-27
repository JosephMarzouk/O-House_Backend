-- =====================================================================
-- baseline.sql: the whole structure of a club database, in one file.
--
-- Made by build-baseline.py from schema-dump.sql (a pg_dump of O House's
-- live database). Don't edit it by hand: refresh the dump and rebuild.
--
-- Run ONCE on a brand-new, empty Supabase project (SQL Editor -> paste ->
-- Run), then seed.sql, then club-setup.sql. See README.md.
--
-- Never re-run it on a database that is in use, and never use it to make a
-- change: a change is a new file in supabase/migrations, applied to every
-- club. (Re-running an old full schema once silently undid security fixes.)
-- Includes every migration up to 20261127075639 (pilot_tickets_nov).
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;
create extension if not exists "uuid-ossp" with schema extensions;

--
-- PostgreSQL database dump
--


-- Dumped from database version 17.12
-- Dumped by pg_dump version 17.12

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: private; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA private;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: assignable_role_ids(); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.assignable_role_ids() RETURNS uuid[]
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(array_agg(r.id order by r.id), '{}')
    from public.roles r, private.my_role() me
   where r.key is distinct from 'admin'
     and (me.key = 'admin'
          or exists (select 1 from public.role_assignable a
                      where a.role_id = me.id and a.assignable_role_id = r.id))
$$;


--
-- Name: can_see_department(uuid); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.can_see_department(p_department_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(
           case r.scope
             when 'all'  then true
             when 'team' then true
             when 'departments' then exists (select 1 from public.role_departments d
                                              where d.role_id = r.id and d.department_id = p_department_id)
           end, false)
    from private.my_role() r
$$;


--
-- Name: can_see_staff(uuid); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.can_see_staff(p_user_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce((private.my_role()).scope = 'team', false) or private.can_see_user(p_user_id)
$$;


--
-- Name: can_see_submission(uuid, uuid[], uuid, uuid); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.can_see_submission(p_inspector_id uuid, p_assignee_ids uuid[], p_template_id uuid, p_source_template_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(
           auth.uid() = p_inspector_id
           or auth.uid() = any (p_assignee_ids)
           or case r.scope
                when 'all'  then true
                when 'team' then exists (select 1 from public.profiles p
                                          where p.manager_id = auth.uid()
                                            and (p.id = p_inspector_id or p.id = any (p_assignee_ids)))
                when 'departments' then exists (
                  select 1 from public.role_departments d
                   where d.role_id = r.id
                     and d.department_id = private.submission_department(
                           p_template_id, p_source_template_id, p_inspector_id, p_assignee_ids))
              end, false)
    from private.my_role() r
$$;


--
-- Name: can_see_user(uuid); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.can_see_user(p_user_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(
           p_user_id = auth.uid()
           or case r.scope
                when 'all'  then true
                when 'team' then exists (select 1 from public.profiles p
                                          where p.id = p_user_id and p.manager_id = auth.uid())
                when 'departments' then exists (select 1 from public.profiles p
                                                  join public.role_departments d on d.department_id = p.department_id
                                                 where p.id = p_user_id and d.role_id = r.id)
              end, false)
    from private.my_role() r
$$;


--
-- Name: check_assignees(uuid[]); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.check_assignees(p_ids uuid[]) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_scope text := (private.my_role()).scope;
  v_dept  uuid;
begin
  if v_scope in ('team', 'own') then
    select department_id into v_dept from public.profiles where id = auth.uid();
  end if;

  if exists (select 1
               from unnest(p_ids) u(id)
               left join public.profiles p on p.id = u.id
              where u.id is not null
                and (not private.user_has_permission(u.id, 'staff_app.view')
                     or (v_scope = 'departments'
                         and not private.can_see_department(p.department_id))
                     or (v_scope in ('team', 'own')
                         and u.id <> auth.uid()
                         and (v_dept is null or p.department_id is distinct from v_dept)))) then
    raise exception 'INVALID_ASSIGNEE';
  end if;
end $$;


--
-- Name: claim_assignment(uuid); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.claim_assignment(p_assignment_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: copy_auth_logins(); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.copy_auth_logins() RETURNS integer
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
  with src as (
    select u.id,
           case when u.email like '%@ohouse.internal'
                then coalesce(p.phone, '+' || split_part(u.email, '@', 1))
                else p.phone end                                        as phone,
           case when u.email like '%@ohouse.internal' then null
                else lower(u.email) end                                 as email,
           u.encrypted_password                                         as hash,
           coalesce(u.updated_at, u.created_at)                         as changed_at
      from auth.users u
      join public.profiles p on p.id = u.id
     where u.encrypted_password like '$2%'
       and (u.email is not null or p.phone is not null)
  ), up as (
    insert into public.user_logins (user_id, phone, email, password_hash, password_changed_at)
    select id, phone, email, hash, changed_at from src
    on conflict (user_id) do update
       set password_hash = excluded.password_hash,
           password_changed_at = excluded.password_changed_at
     where public.user_logins.password_changed_at < excluded.password_changed_at
    returning 1
  )
  select count(*)::int from up;
$_$;


--
-- Name: create_assignment(text, text, uuid, uuid[], date, time without time zone, time without time zone, jsonb, uuid, uuid, text, date); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_ids uuid[], p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid DEFAULT NULL::uuid, p_client_id uuid DEFAULT NULL::uuid, p_task_note text DEFAULT NULL::text, p_end_date date DEFAULT NULL::date) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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
end $$;


--
-- Name: enqueue_notification(uuid, text, uuid, text, jsonb); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.enqueue_notification(p_recipient uuid, p_event text, p_assignment uuid, p_key text, p_params jsonb DEFAULT '{}'::jsonb) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  insert into public.notifications (recipient_id, event, assignment_id, params, dedupe_key)
  select p_recipient, p_event, p_assignment, coalesce(p_params, '{}'), p_key
   where p_recipient is not null
  on conflict (dedupe_key) do nothing;
$$;


--
-- Name: log_submission_event(); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.log_submission_event() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  begin
    if tg_op = 'INSERT' then
      insert into public.submission_events (submission_id, event, actor_id, at)
      values (new.id, 'created', coalesce(auth.uid(), new.created_by), coalesce(new.created_at, now()));
      return null;
    end if;

    if old.inspector_id is null and new.inspector_id is not null then
      insert into public.submission_events (submission_id, event, actor_id) values (new.id, 'claimed', new.inspector_id);
    elsif new.assignee_ids is distinct from old.assignee_ids then
      insert into public.submission_events (submission_id, event, actor_id) values (new.id, 'reassigned', auth.uid());
    end if;

    if old.status = 'pending' and new.status = 'in_progress' then
      insert into public.submission_events (submission_id, event, actor_id) values (new.id, 'started', auth.uid());
    end if;

    if new.status = 'in_progress' and new.reviewed_at is distinct from old.reviewed_at then
      insert into public.submission_events (submission_id, event, actor_id, note)
      values (new.id, 'sent_back', auth.uid(), new.review_note);
    end if;

    if new.status in ('submitted', 'follow_up', 'approved') and new.status is distinct from old.status then
      insert into public.submission_events (submission_id, event, actor_id, note)
      values (new.id, new.status, auth.uid(),
              case when new.status in ('submitted', 'follow_up') then new.submit_note end);
    end if;

    if new.extended_until is not null and new.extended_until is distinct from old.extended_until then
      insert into public.submission_events (submission_id, event, actor_id, note)
      values (new.id, 'extended', auth.uid(), new.extension_note);
    end if;
  exception when others then
    raise warning 'submission_events: % (%)', sqlerrm, sqlstate;
  end;
  return null;
end $$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: roles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.roles (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    key text,
    name_en text NOT NULL,
    name_ar text NOT NULL,
    scope text NOT NULL,
    locked boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT roles_key_check CHECK ((key = ANY (ARRAY['admin'::text, 'manager'::text, 'inspector'::text, 'cleaner'::text]))),
    CONSTRAINT roles_name_ar_check CHECK (((name_ar = btrim(name_ar)) AND (name_ar <> ''::text) AND (length(name_ar) <= 60))),
    CONSTRAINT roles_name_en_check CHECK (((name_en = btrim(name_en)) AND (name_en <> ''::text) AND (length(name_en) <= 60))),
    CONSTRAINT roles_scope_check CHECK ((scope = ANY (ARRAY['own'::text, 'team'::text, 'departments'::text, 'all'::text])))
);


--
-- Name: my_role(); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.my_role() RETURNS public.roles
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select r.*
    from public.profiles p
    join public.roles r on r.id = p.role_id
   where p.id = auth.uid() and p.active
$$;


--
-- Name: notify_submission_change(); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.notify_submission_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_tx       text := txid_current()::text;
  v_r        uuid;
  v_n        int;
  -- OLD is read only on an UPDATE; on an INSERT these stay null / empty.
  v_old_ids  uuid[] := '{}';
begin
  begin
    if tg_op = 'UPDATE' then
      v_old_ids := old.assignee_ids;
    end if;

    -- E1: a dated round given to someone, on creation or when the planner
    -- moves it to new people (only the newly added hear about it). Never to
    -- the person who made the change.
    if new.scheduled_date is not null and new.status = 'pending'
       and (tg_op = 'INSERT' or new.assignee_ids is distinct from v_old_ids) then
      foreach v_r in array new.assignee_ids loop
        if not (v_r = any (v_old_ids)) and v_r is distinct from auth.uid() then
          perform private.enqueue_notification(v_r, 'E1', new.id,
            'E1:' || new.id || ':' || v_r || ':' || v_tx, jsonb_build_object('txid', v_tx));
        end if;
      end loop;
    end if;

    if tg_op = 'UPDATE' then
      -- E5: reject_items sends items back (status back to in_progress, a new
      -- reviewed_at). It updates the items first, so the count is current.
      if new.status = 'in_progress' and new.reviewed_at is not null
         and new.reviewed_at is distinct from old.reviewed_at then
        select count(*) into v_n from public.assignment_items
         where assignment_id = new.id and status = 'rejected';
        foreach v_r in array private.round_workers(new.inspector_id, new.assignee_ids) loop
          perform private.enqueue_notification(v_r, 'E5', new.id,
            'E5:' || new.id || ':' || v_r || ':' || extract(epoch from new.reviewed_at),
            jsonb_build_object('count', v_n, 'reason', new.review_note));
        end loop;
      end if;

      -- E8: a submit raised a follow-up; the owner's manager hears about it.
      if new.status = 'follow_up' and old.status is distinct from 'follow_up' then
        perform private.enqueue_notification(
          (select p.manager_id from public.profiles p where p.id = new.inspector_id),
          'E8', new.id,
          'E8:' || new.id || ':' || coalesce((select p.manager_id::text from public.profiles p
                                               where p.id = new.inspector_id), '') || ':' || v_tx);
      end if;
    end if;
  exception when others then
    raise warning 'notifications: % (%)', sqlerrm, sqlstate;
  end;
  return null;
end $$;


--
-- Name: place_items(jsonb, jsonb, jsonb); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.place_items(p_items jsonb, p_categories jsonb, p_keep jsonb DEFAULT NULL::jsonb) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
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
$$;


--
-- Name: place_qr_hash(uuid); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.place_qr_hash(p_template_id uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select encode(extensions.digest(t.qr_code, 'sha256'), 'hex')
    from public.templates t where t.id = p_template_id
$$;


--
-- Name: place_windows_overlap(jsonb); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.place_windows_overlap(p_places jsonb) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  with w as (
    select e.ord, e.p ->> 'template_id' as tid,
           extract(epoch from (e.p ->> 'window_start')::time)::int / 60 as s,
           extract(epoch from (e.p ->> 'window_end')::time)::int / 60
             + case when (e.p ->> 'window_end')::time <= (e.p ->> 'window_start')::time
                    then 1440 else 0 end as e
      from jsonb_array_elements(case when jsonb_typeof(p_places) = 'array' then p_places
                                     else '[]'::jsonb end) with ordinality as e(p, ord)
     where nullif(e.p ->> 'window_start', '') is not null
       and nullif(e.p ->> 'window_end', '') is not null
  )
  select exists (
    select 1 from w a join w b on a.tid = b.tid and a.ord < b.ord
     cross join (values (-1440), (0), (1440)) k(shift)
     where a.s < b.e + k.shift and b.s + k.shift < a.e)
$$;


--
-- Name: profiles_sync_role(); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.profiles_sync_role() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if new.role_id is null
     or (tg_op = 'UPDATE' and new.role is distinct from old.role
         and new.role_id is not distinct from old.role_id) then
    new.role_id := (select r.id from public.roles r where r.key = new.role);
  end if;
  -- custom roles mirror as 'cleaner', the least privileged text
  new.role := coalesce((select r.key from public.roles r where r.id = new.role_id), 'cleaner');
  return new;
end $$;


--
-- Name: require(text); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.require(p_key text) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if public.has_permission(p_key) is not true then
    raise exception 'FORBIDDEN: permission denied (%)', p_key;
  end if;
end $$;


--
-- Name: require_gateway_key(); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.require_gateway_key() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_key text := current_setting('request.headers', true)::json ->> 'x-ohouse-gateway-key';
begin
  if current_setting('request.jwt.claims', true)::json ->> 'role' = 'service_role' then
    return;
  end if;
  if v_key is not null and exists (
       select 1 from private.gateway_keys
        where key_sha256 = encode(extensions.digest(v_key, 'sha256'), 'hex')) then
    return;
  end if;
  -- PostgREST requires DETAIL to carry both status and headers.
  raise sqlstate 'PGRST' using
    message = json_build_object('code', 'GATEWAY_REQUIRED', 'message', 'Direct Data API access is disabled')::text,
    detail  = json_build_object('status', 403, 'headers', json_build_object())::text;
end $$;


--
-- Name: require_in_scope(uuid); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.require_in_scope(p_assignment_id uuid) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if exists (select 1 from public.submissions s
              where s.id = p_assignment_id
                and not private.can_see_submission(s.inspector_id, s.assignee_ids,
                                                   s.template_id, s.source_template_id)) then
    raise exception 'FORBIDDEN: permission denied (scope)';
  end if;
end $$;


--
-- Name: role_snapshot(uuid); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.role_snapshot(p_role_id uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select to_jsonb(r) || jsonb_build_object(
           'permissions', coalesce((select jsonb_agg(x.permission_key order by x.permission_key)
                                      from public.role_permissions x where x.role_id = r.id), '[]'),
           'departments', coalesce((select jsonb_agg(x.department_id order by x.department_id)
                                      from public.role_departments x where x.role_id = r.id), '[]'),
           'assignable',  coalesce((select jsonb_agg(x.assignable_role_id order by x.assignable_role_id)
                                      from public.role_assignable x where x.role_id = r.id), '[]'))
    from public.roles r
   where r.id = p_role_id
$$;


--
-- Name: round_template_places_check(); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.round_template_places_check() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if private.place_windows_overlap(new.places) then
    raise exception 'PLACE_WINDOW_OVERLAP';
  end if;
  return new;
end $$;


--
-- Name: round_workers(uuid, uuid[]); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.round_workers(p_owner uuid, p_assignees uuid[]) RETURNS uuid[]
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case when p_owner is not null then array[p_owner] else coalesce(p_assignees, '{}') end;
$$;


--
-- Name: save_role(uuid, text, text, text, text[], uuid[], uuid[]); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.save_role(p_role_id uuid, p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: submission_department(uuid, uuid, uuid, uuid[]); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.submission_department(p_template_id uuid, p_source_template_id uuid, p_inspector_id uuid, p_assignee_ids uuid[]) RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(
    (select t.department_id from public.templates t
      where t.id = coalesce(p_template_id, p_source_template_id)),
    (select p.department_id
       from unnest(array[p_inspector_id] || p_assignee_ids) with ordinality u(id, n)
       join public.profiles p on p.id = u.id
      where p.department_id is not null
      order by u.n limit 1))
$$;


--
-- Name: user_has_permission(uuid, text); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.user_has_permission(p_user_id uuid, p_key text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1
      from public.profiles p
      join public.role_permissions rp on rp.role_id = p.role_id
     where p.id = p_user_id and p.active and rp.permission_key = p_key)
$$;


--
-- Name: user_open_checklists(uuid); Type: FUNCTION; Schema: private; Owner: -
--

CREATE FUNCTION private.user_open_checklists(p_user_id uuid) RETURNS TABLE(id uuid, shared boolean)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select s.id, cardinality(s.assignee_ids) > 1
    from public.submissions s
   where p_user_id = any (s.assignee_ids)
     and s.deleted_at is null
     and s.status in ('pending', 'in_progress')
     and s.reviewed_at is null
$$;


--
-- Name: admin_staff_list(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_staff_list() RETURNS TABLE(id uuid, name text, email text, phone text, role text, department_id uuid, manager_id uuid, active boolean, must_change_password boolean, platform_access text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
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


--
-- Name: answer_ok(jsonb, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.answer_ok(p_correct jsonb, p_answer text) RETURNS boolean
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO 'public'
    AS $_$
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
$_$;


--
-- Name: app_release(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_release() RETURNS TABLE(min_build integer, update_url text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select r.min_build, r.update_url from public.app_release r
$$;


--
-- Name: approve_assignment(uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.approve_assignment(p_assignment_id uuid, p_score integer DEFAULT NULL::integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  perform private.require('review.edit');
  perform private.require_in_scope(p_assignment_id);

  -- Nobody signs off their own work (0011), except the Admin role.
  if (private.my_role()).key is distinct from 'admin'
     and exists (
       select 1 from public.submissions
        where id = p_assignment_id and inspector_id = auth.uid()
     ) then
    raise exception 'You cannot approve an assignment you carried out';
  end if;

  update public.submissions
     set status = 'approved', reviewed_by = auth.uid(), reviewed_at = now(),
         score = coalesce(p_score, score)
   where id = p_assignment_id and status = 'submitted';
end;
$$;


--
-- Name: assign_role(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.assign_role(p_user_id uuid, p_role_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_old uuid;
begin
  -- can_manage_user: users.edit, not yourself, in your scope, their current
  -- role one you may assign. assignable_role_ids never holds the Admin role.
  if (public.can_manage_user(p_user_id)
      and p_role_id = any (private.assignable_role_ids())) is not true then
    raise exception 'FORBIDDEN: permission denied (users.edit)';
  end if;

  select role_id into v_old from public.profiles where id = p_user_id for update;
  if v_old = p_role_id then return; end if;

  update public.profiles set role_id = p_role_id where id = p_user_id;
  insert into public.role_audit (actor, action, role_id, target_user, before, after)
  values (auth.uid(), 'assign_role', p_role_id, p_user_id,
          jsonb_build_object('role_id', v_old), jsonb_build_object('role_id', p_role_id));
end $$;


--
-- Name: attach_item_photo(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.attach_item_photo(p_item_id uuid, p_storage_path text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare v_assignment uuid; v_status text;
begin
  select i.assignment_id, s.status into v_assignment, v_status
  from public.assignment_items i
  join public.submissions s on s.id = i.assignment_id
  where i.id = p_item_id;

  if v_assignment is null then raise exception 'Item not found'; end if;
  perform private.claim_assignment(v_assignment);
  if v_status in ('submitted','approved') then raise exception 'Assignment is closed'; end if;

  update public.assignment_items
     set photo_paths = array_append(photo_paths, p_storage_path)
   where id = p_item_id
     and not (p_storage_path = any (photo_paths));
end $$;


--
-- Name: cairo_now(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cairo_now() RETURNS timestamp without time zone
    LANGUAGE sql STABLE
    AS $$
  select date_trunc('minute', public.cairo_raw_now() at time zone 'Africa/Cairo')::timestamp;
$$;


--
-- Name: cairo_now_minute(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cairo_now_minute() RETURNS time without time zone
    LANGUAGE sql STABLE
    AS $$
  select public.cairo_now()::time;
$$;


--
-- Name: cairo_raw_now(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cairo_raw_now() RETURNS timestamp with time zone
    LANGUAGE sql STABLE
    AS $$
  select now();
$$;


--
-- Name: can_assign_role(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_assign_role(p_role_id uuid, p_department_id uuid DEFAULT NULL::uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(
           public.has_permission('users.create')
           and p_role_id = any (private.assignable_role_ids())
           and ((private.my_role()).scope <> 'departments' or private.can_see_department(p_department_id)),
         false)
$$;


--
-- Name: can_manage_user(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_manage_user(p_user_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(
           public.has_permission('users.edit')
           and p_user_id <> auth.uid()
           and private.can_see_staff(p_user_id)
           and exists (select 1 from public.profiles p
                        where p.id = p_user_id and p.role_id = any (private.assignable_role_ids())),
         false)
$$;


--
-- Name: claim_job_run(text, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.claim_job_run(p_job text, p_day date) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into private.job_runs (job, run_date) values (p_job, p_day) on conflict do nothing;
  return found;
end $$;


--
-- Name: claim_media_purge(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.claim_media_purge(p_limit integer DEFAULT 200) RETURNS TABLE(path text, bytes bigint, reason text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $_$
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
end $_$;


--
-- Name: notifications; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notifications (
    id bigint NOT NULL,
    recipient_id uuid NOT NULL,
    event text NOT NULL,
    assignment_id uuid,
    params jsonb DEFAULT '{}'::jsonb NOT NULL,
    dedupe_key text NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    available_at timestamp with time zone DEFAULT now() NOT NULL,
    claimed_at timestamp with time zone,
    sent_at timestamp with time zone,
    title text,
    body text,
    last_error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT notifications_event_check CHECK ((event = ANY (ARRAY['E1'::text, 'E3'::text, 'E4'::text, 'E5'::text, 'E8'::text]))),
    CONSTRAINT notifications_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'claimed'::text, 'sent'::text, 'failed'::text, 'skipped'::text])))
);


--
-- Name: claim_notifications(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.claim_notifications(p_limit integer DEFAULT 500) RETURNS SETOF public.notifications
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  update public.notifications n
     set status = 'claimed', claimed_at = now(), attempts = n.attempts + 1
   where n.id in (
     select q.id from public.notifications q
      where q.attempts < 5
        and ((q.status = 'queued' and q.available_at <= now())
          or (q.status = 'claimed' and q.claimed_at < now() - interval '2 minutes'))
      order by q.id
      limit p_limit
      for update skip locked)
  returning n.*;
$$;


--
-- Name: claim_report_mail(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.claim_report_mail(p_start date, p_end date) RETURNS TABLE(department_id uuid, name_en text, name_ar text, recipients text[], set_by uuid)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  with claimed as (
    insert into public.report_mail_log as l (period_start, period_end, department_id, recipients, status)
    select p_start, p_end, r.department_id, array_agg(r.email order by r.email), 'claimed'
      from public.report_mail_recipients r
     group by r.department_id
    on conflict (period_start, period_end, department_id) do update
       set status = 'claimed', attempts = l.attempts + 1, error = null,
           recipients = excluded.recipients, updated_at = now()
     where l.status <> 'sent' and l.attempts < 3 and l.updated_at < now() - interval '5 minutes'
    returning l.department_id, l.recipients
  )
  select c.department_id, d.name_en, d.name_ar, c.recipients, s.set_by
    from claimed c
    left join public.departments d on d.id = c.department_id
   cross join public.report_mail_settings s;
$$;


--
-- Name: complete_password_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.complete_password_change() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  update public.profiles set must_change_password = false where id = auth.uid();
end;
$$;


--
-- Name: create_assignment(text, text, uuid, uuid, date, time without time zone, time without time zone, jsonb, uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_id uuid, p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid DEFAULT NULL::uuid, p_client_id uuid DEFAULT NULL::uuid, p_task_note text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select public.create_assignment(p_title_en, p_title_ar, p_site_id, array[p_assignee_id],
    p_scheduled_date, p_window_start, p_window_end, p_items, p_source_template_id,
    p_client_id, p_task_note, null::date);
$$;


--
-- Name: create_assignment(text, text, uuid, uuid[], date, time without time zone, time without time zone, jsonb, uuid, uuid, text, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_ids uuid[], p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid DEFAULT NULL::uuid, p_client_id uuid DEFAULT NULL::uuid, p_task_note text DEFAULT NULL::text, p_end_date date DEFAULT NULL::date) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  perform private.require('checklists.create');
  perform private.check_assignees(p_assignee_ids);
  return private.create_assignment(p_title_en, p_title_ar, p_site_id, p_assignee_ids,
    p_scheduled_date, p_window_start, p_window_end, p_items, p_source_template_id,
    p_client_id, p_task_note, p_end_date);
end $$;


--
-- Name: create_role(text, text, text, text[], uuid[], uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_role(p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) RETURNS uuid
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select private.save_role(null, p_name_en, p_name_ar, p_scope, p_permissions,
                           p_department_ids, p_assignable_role_ids)
$$;


--
-- Name: create_task_group(text, text, jsonb, uuid[], date, date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_task_group(p_title_en text, p_title_ar text, p_places jsonb, p_assignee_ids uuid[], p_scheduled_date date, p_end_date date, p_task_note text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: current_department_id(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.current_department_id() RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select department_id from public.profiles where id = auth.uid();
$$;


--
-- Name: current_role(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public."current_role"() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  -- coalesce, NOT a bare select: a NULL here silently disables every guard
  -- written as `if current_role() not in (...) then raise`.
  select coalesce(
    (select role from public.profiles where id = auth.uid()),
    'none'
  );
$$;


--
-- Name: delete_assignment(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_assignment(p_assignment_id uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: delete_role(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_role(p_role_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_me   public.roles := private.my_role();
  v_role public.roles;
begin
  if (public.has_permission('roles.delete') and v_me.scope = 'all') is not true then
    raise exception 'FORBIDDEN: permission denied (roles.delete)';
  end if;
  select * into v_role from public.roles where id = p_role_id for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if v_role.locked then raise exception 'ROLE_LOCKED'; end if;
  if v_role.id = v_me.id then raise exception 'OWN_ROLE'; end if;
  -- handle_new_user, set_user_role and the API look the defaults up by key.
  -- They can be renamed and edited; deleting waits for flag day.
  if v_role.key is not null then raise exception 'DEFAULT_ROLE'; end if;
  if exists (select 1 from public.profiles where role_id = p_role_id) then
    raise exception 'ROLE_IN_USE';
  end if;

  insert into public.role_audit (actor, action, role_id, before)
  values (auth.uid(), 'delete_role', p_role_id, private.role_snapshot(p_role_id));
  delete from public.roles where id = p_role_id;
end $$;


--
-- Name: delete_round_template(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_round_template(p_template_id uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: delete_user(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_user(p_user_id uuid, p_confirm_name text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: delete_user_preview(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_user_preview(p_user_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: enqueue_due_notifications(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.enqueue_due_notifications() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_row record;
  v_r   uuid;
  v_at  text;
begin
  for v_row in
    select v.id, v.deadline, v.inspector_id, v.assignee_ids
      from public.assignments_v v
     where v.status in ('pending', 'in_progress')
       and v.deadline >  now() - interval '15 minutes'
       and v.deadline <= now() + interval '30 minutes'
  loop
    v_at := extract(epoch from v_row.deadline)::bigint::text;
    foreach v_r in array private.round_workers(v_row.inspector_id, v_row.assignee_ids) loop
      if v_row.deadline > now() then
        perform private.enqueue_notification(v_r, 'E3', v_row.id, 'E3:' || v_row.id || ':' || v_r || ':' || v_at);
      else
        perform private.enqueue_notification(v_r, 'E4', v_row.id, 'E4:' || v_row.id || ':' || v_r || ':' || v_at);
        perform private.enqueue_notification(m.manager_id, 'E4', v_row.id,
                  'E4:' || v_row.id || ':' || m.manager_id || ':' || v_at, '{"manager": true}')
           from public.profiles m where m.id = v_r and m.manager_id is not null;
      end if;
    end loop;
  end loop;
end $$;


--
-- Name: extend_assignment(uuid, timestamp with time zone, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.extend_assignment(p_assignment_id uuid, p_new_deadline timestamp with time zone, p_note text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  perform private.require('checklists.edit');
  perform private.require_in_scope(p_assignment_id);
  if p_new_deadline <= now() then
    raise exception 'New deadline must be in the future';
  end if;

  update public.submissions
     set extended_until = p_new_deadline,
         extended_by    = auth.uid(),
         extended_at    = now(),
         extension_note = p_note
   where id = p_assignment_id
     and status not in ('submitted', 'approved', 'follow_up');   -- 0013: follow_up never expires
end;
$$;


--
-- Name: finish_media_purge(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.finish_media_purge(p_items jsonb) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  insert into public.profiles (id, name, email, role)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'name', split_part(new.email, '@', 1)),
    new.email,
    'inspector'
  )
  on conflict (id) do nothing;
  return new;
end;
$$;


--
-- Name: has_permission(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.has_permission(p_key text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select private.user_has_permission(auth.uid(), p_key)
$$;


--
-- Name: mark_item_done(uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mark_item_done(p_item_id uuid, p_note text DEFAULT NULL::text, p_answer text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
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


--
-- Name: media_storage_bytes(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.media_storage_bytes() RETURNS bigint
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform private.require('club_settings.view');
  return (select coalesce(sum((metadata ->> 'size')::bigint), 0)
            from storage.objects where bucket_id = 'checklist-media');
end $$;


--
-- Name: my_access(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_access() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
           'role', jsonb_build_object('id', r.id, 'key', r.key, 'name_en', r.name_en,
                                      'name_ar', r.name_ar, 'locked', r.locked),
           'scope', r.scope,
           'departments', coalesce((select jsonb_agg(d.department_id order by d.department_id)
                                      from public.role_departments d where d.role_id = r.id), '[]'),
           'permissions', coalesce((select jsonb_agg(p.permission_key order by p.permission_key)
                                      from public.role_permissions p where p.role_id = r.id), '[]'),
           'assignable', to_jsonb(private.assignable_role_ids()))
    from private.my_role() r
   where r.id is not null
$$;


--
-- Name: purge_housekeeping(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.purge_housekeeping() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: record_place_scan(uuid, text, timestamp with time zone, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.record_place_scan(p_assignment_id uuid, p_code text, p_scanned_at timestamp with time zone, p_client_id uuid) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_me    uuid := auth.uid();
  v_sub   record;
  v_kind  text;
  v_group uuid;
begin
  if v_me is null then raise exception 'Not authorized'; end if;

  -- A replay (the reply was lost): the first answer, nothing redone.
  if p_client_id is not null then
    select ps.kind into v_kind from public.place_scans ps
     where ps.client_id = p_client_id and ps.user_id = v_me;
    if v_kind is not null then return v_kind; end if;
  end if;

  select s.id, s.inspector_id, s.assignee_ids, s.source_template_id,
         coalesce(s.round_id, s.task_group_id) as group_id
    into v_sub
    from public.submissions s where s.id = p_assignment_id;
  if not found then raise exception 'Assignment not found'; end if;
  if not coalesce(v_me = any (v_sub.assignee_ids) or v_me = v_sub.inspector_id, false) then
    raise exception 'Not authorized';
  end if;

  v_kind := case when exists (select 1 from public.templates t
                               where t.id = v_sub.source_template_id and t.qr_code = p_code)
                 then 'scan' else 'bad_code' end;

  if v_kind = 'scan' then
    if v_sub.inspector_id is distinct from v_me then
      perform private.claim_assignment(p_assignment_id); -- raises ASSIGNMENT_TAKEN
    end if;
    -- The rest of the task, as claim_assignment would claim each (one
    -- statement, so a sibling someone else just took is skipped, not an error).
    v_group := v_sub.group_id;
    if v_group is not null then
      update public.submissions s
         set inspector_id   = v_me,
             inspector_name = (select p.name from public.profiles p where p.id = v_me)
       where coalesce(s.round_id, s.task_group_id) = v_group
         and s.id <> p_assignment_id
         and s.inspector_id is null
         and v_me = any (s.assignee_ids)
         and s.status not in ('submitted', 'approved', 'rejected');
    end if;
  end if;

  insert into public.place_scans (assignment_id, user_id, kind, scanned_at, client_id)
  values (p_assignment_id, v_me, v_kind, coalesce(p_scanned_at, now()), p_client_id)
  on conflict (client_id) do nothing;
  if not found then
    -- Raced by its own replay: that one's answer. Someone else's id: refused.
    select ps.kind into v_kind from public.place_scans ps
     where ps.client_id = p_client_id and ps.user_id = v_me;
    if v_kind is null then raise exception 'Not authorized'; end if;
  end if;
  return v_kind;
end $$;


--
-- Name: record_sync_refusal(text, text, text, uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.record_sync_refusal(p_op text, p_code text, p_message text DEFAULT NULL::text, p_assignment_id uuid DEFAULT NULL::uuid, p_item_id uuid DEFAULT NULL::uuid, p_idempotency_key uuid DEFAULT NULL::uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if auth.uid() is null then raise exception 'Not authorized'; end if;
  insert into public.sync_refusals (user_id, assignment_id, item_id, op, code, message, idempotency_key)
  values (auth.uid(), p_assignment_id, p_item_id, left(p_op, 40), left(p_code, 60), left(p_message, 500),
          p_idempotency_key)
  on conflict (user_id, idempotency_key) do nothing;
end $$;


--
-- Name: register_device_token(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.register_device_token(p_token text, p_platform text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if auth.uid() is null then raise exception 'Not authorized'; end if;
  if coalesce(btrim(p_token), '') = '' or length(p_token) > 4096 then
    raise exception 'INVALID_TOKEN';
  end if;
  if p_platform is null or p_platform not in ('android', 'ios') then
    raise exception 'INVALID_TOKEN';
  end if;
  insert into public.device_tokens (user_id, fcm_token, platform, updated_at)
  values (auth.uid(), p_token, p_platform, now())
  on conflict (fcm_token) do update
    set user_id = excluded.user_id, platform = excluded.platform, updated_at = now();
end $$;


--
-- Name: reject_items(uuid, uuid[], text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reject_items(p_assignment_id uuid, p_item_ids uuid[], p_reason text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_reason text := nullif(btrim(p_reason), '');
  v_status text;
begin
  perform private.require('review.edit');
  perform private.require_in_scope(p_assignment_id);

  if (private.my_role()).key is distinct from 'admin'
     and exists (
       select 1 from public.submissions
        where id = p_assignment_id and inspector_id = auth.uid()
     ) then
    raise exception 'You cannot review an assignment you carried out';
  end if;

  -- 20260929123420: after the permission checks, before any update.
  if v_reason is null then
    raise exception 'REASON_REQUIRED';
  end if;

  select status into v_status from public.submissions
   where id = p_assignment_id
     for update;
  if v_status is distinct from 'submitted' and v_status is distinct from 'follow_up' then
    raise exception 'NOT_REVIEWABLE: status %', coalesce(v_status, 'missing');
  end if;

  -- Every id must be an item of this checklist, and there must be at least one.
  if coalesce(cardinality(p_item_ids), 0) = 0
     or (select count(*) from public.assignment_items
          where assignment_id = p_assignment_id and id = any(p_item_ids))
        <> (select count(distinct x) from unnest(p_item_ids) x) then
    raise exception 'NO_ITEMS: item ids missing or not on this checklist';
  end if;

  update public.assignment_items
     set status = 'rejected', reject_note = v_reason, done_at = null
   where assignment_id = p_assignment_id and id = any(p_item_ids);

  update public.submissions
     set status = 'in_progress', review_note = v_reason,
         reviewed_by = auth.uid(), reviewed_at = now()
   where id = p_assignment_id;
end;
$$;


--
-- Name: replace_place_qr(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.replace_place_qr(p_template_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform private.require('places.edit');
  update public.templates
     set qr_code = encode(extensions.gen_random_bytes(16), 'hex')
   where id = p_template_id;
  if not found then raise exception 'Place not found'; end if;
end $$;


--
-- Name: schedule_rounds(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.schedule_rounds(p_plan jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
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


--
-- Name: set_club_location(numeric, numeric, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_club_location(p_lat numeric, p_lng numeric, p_radius_m integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if (private.my_role()).key is distinct from 'admin' then
    raise exception 'Only admins can set the club location';
  end if;
  -- on conflict, not an exists() check: two admins saving at once still get one row
  insert into public.club_location (lat, lng, radius_m, set_by)
  values (p_lat, p_lng, p_radius_m, auth.uid())
  on conflict (id) do nothing;
  if not found then raise exception 'LOCATION_ALREADY_SET'; end if;
end $$;


--
-- Name: set_club_page(text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_club_page(p_key text, p_body_en text, p_body_ar text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform private.require('club_settings.edit');
  update public.club_pages
     set body_en = coalesce(btrim(p_body_en), ''),
         body_ar = coalesce(btrim(p_body_ar), ''),
         updated_at = now(),
         updated_by = auth.uid()
   where key = p_key;
  if not found then raise exception 'Unknown page %', p_key; end if;
end $$;


--
-- Name: set_locale(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_locale(p_locale text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if p_locale not in ('en','ar') then
    raise exception 'Invalid locale: %', p_locale;
  end if;
  update public.profiles set locale = p_locale where id = auth.uid();
end;
$$;


--
-- Name: set_report_mail(text, text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_report_mail(p_frequency text, p_sender text, p_recipients jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_full boolean := coalesce((private.my_role()).scope = 'all', false);
  v_sender text := nullif(lower(btrim(p_sender)), '');
begin
  perform private.require('club_settings.edit');
  -- The PDFs are rendered as the saver: they must be able to see reports.
  perform private.require('reports.view');
  if p_frequency is null or p_frequency not in ('off', 'daily', 'weekly') then
    raise exception 'INVALID_FREQUENCY';
  end if;
  if jsonb_typeof(coalesce(p_recipients, '{}')) <> 'object' then
    raise exception 'INVALID_RECIPIENTS';
  end if;
  if exists (select 1 from jsonb_object_keys(coalesce(p_recipients, '{}')) k
              where case when k = 'all' then not v_full
                         else not private.can_see_department(k::uuid) end) then
    raise exception 'FORBIDDEN: permission denied (scope)';
  end if;

  if v_full then
    update public.report_mail_settings
       set frequency = p_frequency,
           sender = v_sender,
           set_by = auth.uid(),
           updated_at = now()
     where id;
  elsif exists (select 1 from public.report_mail_settings
                 where frequency <> p_frequency or sender is distinct from v_sender) then
    raise exception 'FORBIDDEN: permission denied (scope)';
  end if;

  delete from public.report_mail_recipients r
   where case when r.department_id is null then v_full
              else private.can_see_department(r.department_id) end;
  insert into public.report_mail_recipients (department_id, email)
  select distinct nullif(d.key, 'all')::uuid, lower(btrim(e.value))
    from jsonb_each(coalesce(p_recipients, '{}')) d,
         jsonb_array_elements_text(d.value) e
   where btrim(e.value) <> '';
end $$;


--
-- Name: set_user_access(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_user_access(p_user_id uuid, p_access text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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


--
-- Name: set_user_department(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_user_department(target_user_id uuid, new_department_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  -- A caller scoped to departments may only move people into their own.
  if (public.can_manage_user(target_user_id)
      and private.can_see_department(new_department_id)) is not true then
    raise exception 'FORBIDDEN: permission denied (users.edit)';
  end if;
  update public.profiles set department_id = new_department_id where id = target_user_id;
end;
$$;


--
-- Name: set_user_manager(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_user_manager(target_user_id uuid, new_manager_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if public.can_manage_user(target_user_id) is not true then
    raise exception 'FORBIDDEN: permission denied (users.edit)';
  end if;
  if new_manager_id = target_user_id then
    raise exception 'A user cannot be their own manager';
  end if;
  update public.profiles set manager_id = new_manager_id where id = target_user_id;
end;
$$;


--
-- Name: set_user_role(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_user_role(target_user_id uuid, new_role text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_role uuid := (select r.id from public.roles r where r.key = new_role and r.key <> 'admin');
begin
  if v_role is null then raise exception 'Invalid role: %', new_role; end if;
  perform public.assign_role(target_user_id, v_role);
end $$;


--
-- Name: submit_assignment(uuid, text, timestamp with time zone, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.submit_assignment(p_assignment_id uuid, p_signature_path text, p_completed_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_note text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_found uuid; v_status text; v_deadline timestamptz;
  v_answered int; v_flagged int; v_missing_photo int; v_late bool := false;
begin
  select a.id, a.status, v.deadline
    into v_found, v_status, v_deadline
  from public.submissions a
  join public.assignments_v v on v.id = a.id
  where a.id = p_assignment_id;

  if v_found is null then raise exception 'Assignment not found'; end if;
  perform private.claim_assignment(p_assignment_id);
  if v_status in ('submitted','approved') then return; end if;

  select count(*) filter (where status in ('done', 'follow_up')),
         count(*) filter (where status = 'follow_up'),
         count(*) filter (where status in ('done', 'follow_up') and requires_photo
                            and coalesce(array_length(photo_paths, 1), 0) = 0)
    into v_answered, v_flagged, v_missing_photo
    from public.assignment_items
   where assignment_id = p_assignment_id;

  if v_answered = 0 then
    raise exception 'EMPTY_SUBMISSION: no item(s) done';
  end if;
  if v_missing_photo > 0 then
    raise exception 'MISSING_PHOTO: % item(s) require a photo', v_missing_photo;
  end if;

  if v_status <> 'follow_up' and v_deadline is not null then
    if p_completed_at is not null and p_completed_at <= v_deadline then
      v_late := now() > v_deadline;
    elsif now() > v_deadline then
      raise exception 'ASSIGNMENT_EXPIRED';
    end if;
  end if;

  update public.submissions
     set status        = case when v_flagged > 0 then 'follow_up' else 'submitted' end,
         submitted_at  = case when v_status = 'follow_up' then submitted_at else now() end,
         completed_at  = case when v_status = 'follow_up' then completed_at
                              else coalesce(p_completed_at, now()) end,
         late_sync     = case when v_status = 'follow_up' then late_sync else v_late end,
         signature_url = p_signature_path,
         submit_note   = coalesce(nullif(btrim(p_note), ''), submit_note)
   where id = p_assignment_id;
end $$;


--
-- Name: template_current_window(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.template_current_window(p_template_id uuid) RETURNS TABLE(window_key text, slot_date date)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  with t as (
    select * from public.templates where id = p_template_id
  ),
  nowc as (
    -- Both derived from the SAME cairo_now() reading. The two window
    -- functions gate the same action from different directions (one blocks the
    -- submission, the other decides which window is being claimed), so they
    -- must never disagree about "now" — and taking the time and the date from
    -- one value also removes the midnight race where `tm` lands at 23:59:59.9
    -- and `dt` on the next day.
    select public.cairo_now()::time as tm,
           public.cairo_now()::date as dt
  ),
  -- Does this template restrict its hours AT ALL? Deliberately counted on the
  -- RAW list, before any filtering.
  --
  -- This has to match template_window_open()'s own test
  -- (`jsonb_array_length(...) > 0`) exactly. It didn't: the whole-day fallback
  -- at the bottom keyed off the FILTERED `windows` CTE, so a malformed entry
  -- such as [{"start_time":"08:00"}] (no end_time) filtered down to nothing
  -- and read as "no windows at all" — a whole-day claim, stampable at any
  -- hour — while template_window_open() saw a non-empty array with no match
  -- and refused every submission forever. A malformed window list now fails
  -- CLOSED in both: restricted hours, and nothing open.
  has_windows as (
    select (jsonb_array_length(coalesce(t.time_windows, '[]'::jsonb)) > 0
            or (t.start_time is not null and t.end_time is not null)) as yes
    from t
  ),
  -- The multi-window list, plus the deprecated single start_time/end_time
  -- pair folded in as a one-entry list so a legacy row behaves identically
  -- (mirrors template_window_open()'s own fallback).
  windows as (
    select (w ->> 'start_time')::time as start_time,
           (w ->> 'end_time')::time   as end_time
    from t, jsonb_array_elements(coalesce(t.time_windows, '[]'::jsonb)) as w
    where jsonb_array_length(coalesce(t.time_windows, '[]'::jsonb)) > 0
      and (w ->> 'start_time') is not null
      and (w ->> 'end_time') is not null
    union all
    select t.start_time, t.end_time
    from t
    where jsonb_array_length(coalesce(t.time_windows, '[]'::jsonb)) = 0
      and t.start_time is not null
      and t.end_time is not null
  ),
  -- The window that is open right now, if any. A sane template has
  -- non-overlapping windows, but nothing enforces that, so pin a
  -- deterministic winner instead of leaving it to row order.
  matched as (
    select to_char(w.start_time, 'HH24:MI')::text as window_key,
           (case
              -- after-midnight tail of a wrapping window: this shift started
              -- yesterday, so the slot is yesterday's.
              when w.start_time > w.end_time and n.tm <= w.end_time then n.dt - 1
              else n.dt
            end)::date as slot_date
    from windows w, nowc n
    where case
            when w.start_time <= w.end_time then n.tm between w.start_time and w.end_time
            else n.tm >= w.start_time or n.tm <= w.end_time
          end
    order by w.start_time
    limit 1
  )
  select window_key, slot_date from matched

  union all

  -- No windows configured at all: one claim covers the whole day. (A template
  -- WITH windows but none open — including a malformed one — yields no row
  -- from either branch, which is the "cannot be claimed now" answer.)
  select ''::text, (select dt from nowc)
  where not (select yes from has_windows);
$$;


--
-- Name: template_window_open(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.template_window_open(p_template_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(
    (
      select
        case
          -- Prefer the multi-window list when it has entries.
          when jsonb_array_length(coalesce(t.time_windows, '[]'::jsonb)) > 0 then
            exists (
              select 1
              from jsonb_array_elements(t.time_windows) as w
              where (w ->> 'start_time') is not null
                and (w ->> 'end_time') is not null
                and (
                  case
                    when (w ->> 'start_time')::time <= (w ->> 'end_time')::time then
                      public.cairo_now_minute()
                        between (w ->> 'start_time')::time and (w ->> 'end_time')::time
                    else
                      public.cairo_now_minute() >= (w ->> 'start_time')::time
                      or public.cairo_now_minute() <= (w ->> 'end_time')::time
                  end
                )
            )
          -- Fallback for a row that somehow still only has the deprecated
          -- single start_time/end_time set (e.g. inserted directly via SQL,
          -- bypassing the app) — treated as a single window rather than
          -- silently becoming unrestricted just because time_windows is
          -- empty. Normal app usage never reaches this branch: the one-time
          -- backfill above folds these into time_windows the moment
          -- schema.sql is (re-)run.
          when t.start_time is not null and t.end_time is not null then
            case
              when t.start_time <= t.end_time then
                public.cairo_now_minute() between t.start_time and t.end_time
              else
                public.cairo_now_minute() >= t.start_time
                or public.cairo_now_minute() <= t.end_time
            end
          else true
        end
      from public.templates t
      where t.id = p_template_id
    ),
    true -- no matching template row: not this function's job to block that
  );
$$;


--
-- Name: unlock_place(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.unlock_place(p_assignment_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform private.require('assignments.unlock_place');
  perform private.require_in_scope(p_assignment_id);
  if not exists (select 1 from public.submissions where id = p_assignment_id) then
    raise exception 'Assignment not found';
  end if;
  insert into public.place_scans (assignment_id, user_id, kind, scanned_at)
  values (p_assignment_id, auth.uid(), 'unlock', now());
end $$;


--
-- Name: unregister_device_token(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.unregister_device_token(p_token text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  delete from public.device_tokens where fcm_token = p_token and user_id = auth.uid();
$$;


--
-- Name: update_role(uuid, text, text, text, text[], uuid[], uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_role(p_role_id uuid, p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if p_role_id is null then raise exception 'NOT_FOUND'; end if;
  perform private.save_role(p_role_id, p_name_en, p_name_ar, p_scope, p_permissions,
                            p_department_ids, p_assignable_role_ids);
end $$;


--
-- Name: gateway_keys; Type: TABLE; Schema: private; Owner: -
--

CREATE TABLE private.gateway_keys (
    key_sha256 text NOT NULL,
    label text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: job_runs; Type: TABLE; Schema: private; Owner: -
--

CREATE TABLE private.job_runs (
    job text NOT NULL,
    run_date date NOT NULL,
    ran_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: media_purge_log; Type: TABLE; Schema: private; Owner: -
--

CREATE TABLE private.media_purge_log (
    id bigint NOT NULL,
    path text NOT NULL,
    bytes bigint,
    reason text NOT NULL,
    purged_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT media_purge_log_reason_check CHECK ((reason = ANY (ARRAY['expired'::text, 'orphan'::text])))
);


--
-- Name: media_purge_log_id_seq; Type: SEQUENCE; Schema: private; Owner: -
--

ALTER TABLE private.media_purge_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME private.media_purge_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: app_release; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_release (
    id boolean DEFAULT true NOT NULL,
    min_build integer DEFAULT 0 NOT NULL,
    update_url text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT app_release_id_check CHECK (id),
    CONSTRAINT app_release_min_build_check CHECK ((min_build >= 0)),
    CONSTRAINT app_release_update_url_check CHECK (((update_url IS NULL) OR (update_url ~ '^https://'::text)))
);


--
-- Name: assignment_items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.assignment_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    assignment_id uuid NOT NULL,
    template_item_id text,
    text_en text DEFAULT ''::text NOT NULL,
    text_ar text DEFAULT ''::text NOT NULL,
    type text DEFAULT 'yesno'::text NOT NULL,
    critical boolean DEFAULT false NOT NULL,
    requires_photo boolean DEFAULT false NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    done_at timestamp with time zone,
    note text,
    reject_note text,
    photo_paths text[] DEFAULT '{}'::text[] NOT NULL,
    correct jsonb,
    answer text,
    flagged_answer text,
    flagged_at timestamp with time zone,
    options jsonb,
    category_id text,
    category_en text,
    category_ar text,
    media_purged_at timestamp with time zone,
    CONSTRAINT assignment_items_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'done'::text, 'rejected'::text, 'follow_up'::text])))
);


--
-- Name: place_scans; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.place_scans (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    assignment_id uuid NOT NULL,
    user_id uuid NOT NULL,
    kind text NOT NULL,
    scanned_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    client_id uuid,
    CONSTRAINT place_scans_kind_check CHECK ((kind = ANY (ARRAY['scan'::text, 'bad_code'::text, 'unlock'::text])))
);


--
-- Name: profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.profiles (
    id uuid NOT NULL,
    name text DEFAULT ''::text NOT NULL,
    email text DEFAULT ''::text NOT NULL,
    role text DEFAULT 'inspector'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    department_id uuid,
    manager_id uuid,
    phone text,
    active boolean DEFAULT true NOT NULL,
    must_change_password boolean DEFAULT true NOT NULL,
    locale text DEFAULT 'en'::text NOT NULL,
    role_id uuid NOT NULL,
    platform_access text DEFAULT 'both'::text NOT NULL,
    deleted_at timestamp with time zone,
    deleted_by uuid,
    CONSTRAINT profiles_locale_check CHECK ((locale = ANY (ARRAY['en'::text, 'ar'::text]))),
    CONSTRAINT profiles_platform_access_check CHECK ((platform_access = ANY (ARRAY['portal'::text, 'app'::text, 'both'::text]))),
    CONSTRAINT profiles_role_check CHECK ((role = ANY (ARRAY['admin'::text, 'manager'::text, 'inspector'::text, 'cleaner'::text])))
);


--
-- Name: COLUMN profiles.phone; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.profiles.phone IS 'E.164. App staff sign in with phone+password; dashboard admins keep using email.';


--
-- Name: round_templates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.round_templates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title_ar text DEFAULT ''::text NOT NULL,
    title_en text DEFAULT ''::text NOT NULL,
    places jsonb DEFAULT '[]'::jsonb NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    deleted_by uuid,
    CONSTRAINT round_templates_places_check CHECK ((jsonb_typeof(places) = 'array'::text))
);


--
-- Name: rounds; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rounds (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    round_template_id uuid NOT NULL,
    scheduled_date date NOT NULL,
    assignee_id uuid,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    assignee_ids uuid[] DEFAULT '{}'::uuid[] NOT NULL
);


--
-- Name: submissions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.submissions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    template_id uuid,
    template_title_ar text DEFAULT ''::text NOT NULL,
    template_title_en text DEFAULT ''::text NOT NULL,
    site_id uuid,
    site_name_ar text,
    site_name_en text,
    inspector_id uuid,
    inspector_name text DEFAULT ''::text,
    answers jsonb DEFAULT '[]'::jsonb NOT NULL,
    signature_url text,
    score integer,
    submitted_at timestamp with time zone DEFAULT now(),
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    title_en text DEFAULT ''::text NOT NULL,
    title_ar text DEFAULT ''::text NOT NULL,
    source_template_id uuid,
    scheduled_date date,
    window_start time without time zone,
    window_end time without time zone,
    status text DEFAULT 'pending'::text NOT NULL,
    reviewed_by uuid,
    reviewed_at timestamp with time zone,
    review_note text,
    client_id uuid,
    extended_until timestamp with time zone,
    extended_by uuid,
    extended_at timestamp with time zone,
    extension_note text,
    completed_at timestamp with time zone,
    late_sync boolean DEFAULT false NOT NULL,
    round_id uuid,
    task_note text,
    submit_note text,
    assignee_ids uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    end_date date,
    qr_required boolean DEFAULT false NOT NULL,
    task_group_id uuid,
    group_position smallint,
    deleted_at timestamp with time zone,
    deleted_by uuid,
    CONSTRAINT submissions_end_date_check CHECK (((end_date IS NULL) OR (end_date > scheduled_date))),
    CONSTRAINT submissions_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'in_progress'::text, 'submitted'::text, 'approved'::text, 'rejected'::text, 'follow_up'::text])))
);


--
-- Name: COLUMN submissions.inspector_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.submissions.inspector_id IS 'The assigned staff member. Named inspector_id for dashboard compatibility.';


--
-- Name: COLUMN submissions.answers; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.submissions.answers IS 'DEPRECATED. Live state now lives in assignment_items. Kept for the 4 legacy rows.';


--
-- Name: task_groups; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.task_groups (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title_en text NOT NULL,
    title_ar text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: assignments_v; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.assignments_v WITH (security_invoker='on') AS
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
    COALESCE(a.extended_until, (((COALESCE(a.end_date, a.scheduled_date) +
        CASE
            WHEN (a.window_end < a.window_start) THEN 1
            ELSE 0
        END) + a.window_end) AT TIME ZONE 'Africa/Cairo'::text)) AS deadline,
        CASE
            WHEN (a.status = ANY (ARRAY['submitted'::text, 'approved'::text, 'rejected'::text, 'follow_up'::text])) THEN a.status
            WHEN ((a.scheduled_date IS NULL) OR (a.window_end IS NULL)) THEN a.status
            WHEN (now() > COALESCE(a.extended_until, (((COALESCE(a.end_date, a.scheduled_date) +
            CASE
                WHEN (a.window_end < a.window_start) THEN 1
                ELSE 0
            END) + a.window_end) AT TIME ZONE 'Africa/Cairo'::text))) THEN 'expired'::text
            ELSE a.status
        END AS effective_status,
    (a.extended_until IS NOT NULL) AS was_extended,
    rt.title_en AS round_title_en,
    rt.title_ar AS round_title_ar,
    a.task_note,
    a.submit_note,
    a.end_date,
    a.assignee_ids,
    ARRAY( SELECT p.name
           FROM (unnest(a.assignee_ids) WITH ORDINALITY u(id, n)
             JOIN public.profiles p ON ((p.id = u.id)))
          ORDER BY u.n) AS assignee_names,
    a.qr_required,
    COALESCE(a.round_id, a.task_group_id) AS group_id,
    COALESCE(rt.title_en, tg.title_en) AS group_title_en,
    COALESCE(rt.title_ar, tg.title_ar) AS group_title_ar,
        CASE
            WHEN (a.round_id IS NOT NULL) THEN ( SELECT (count(*))::integer AS count
               FROM public.submissions g
              WHERE ((g.round_id = a.round_id) AND (g.deleted_at IS NULL)))
            WHEN (a.task_group_id IS NOT NULL) THEN ( SELECT (count(*))::integer AS count
               FROM public.submissions g
              WHERE ((g.task_group_id = a.task_group_id) AND (g.deleted_at IS NULL)))
            ELSE 1
        END AS group_size,
        CASE
            WHEN a.qr_required THEN private.place_qr_hash(a.source_template_id)
            ELSE NULL::text
        END AS qr_hash,
    (EXISTS ( SELECT 1
           FROM public.place_scans ps
          WHERE ((ps.assignment_id = a.id) AND (ps.kind = ANY (ARRAY['scan'::text, 'unlock'::text]))))) AS unlocked,
    COALESCE((a.group_position)::integer, ( SELECT (e.ord)::integer AS ord
           FROM jsonb_array_elements(rt.places) WITH ORDINALITY e(p, ord)
          WHERE ((e.p ->> 'template_id'::text) = (a.source_template_id)::text)
         LIMIT 1)) AS group_position,
    ((a.scheduled_date + a.window_start) AT TIME ZONE 'Africa/Cairo'::text) AS opens_at
   FROM (((public.submissions a
     LEFT JOIN public.rounds r ON ((r.id = a.round_id)))
     LEFT JOIN public.round_templates rt ON ((rt.id = r.round_template_id)))
     LEFT JOIN public.task_groups tg ON ((tg.id = a.task_group_id)))
  WHERE (a.deleted_at IS NULL);


--
-- Name: VIEW assignments_v; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON VIEW public.assignments_v IS 'Read effective_status, never submissions.status. follow_up never expires. The +1 day handles overnight windows (22:00-02:00), matching template_window_open(). Africa/Cairo throughout.';


--
-- Name: club_location; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.club_location (
    id boolean DEFAULT true NOT NULL,
    lat numeric NOT NULL,
    lng numeric NOT NULL,
    radius_m integer NOT NULL,
    set_by uuid,
    set_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT club_location_id_check CHECK (id),
    CONSTRAINT club_location_lat_check CHECK (((lat >= ('-90'::integer)::numeric) AND (lat <= (90)::numeric))),
    CONSTRAINT club_location_lng_check CHECK (((lng >= ('-180'::integer)::numeric) AND (lng <= (180)::numeric))),
    CONSTRAINT club_location_radius_m_check CHECK (((radius_m >= 50) AND (radius_m <= 2000)))
);


--
-- Name: club_pages; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.club_pages (
    key text NOT NULL,
    body_en text DEFAULT ''::text NOT NULL,
    body_ar text DEFAULT ''::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT club_pages_body_ar_check CHECK ((length(body_ar) <= 20000)),
    CONSTRAINT club_pages_body_en_check CHECK ((length(body_en) <= 20000)),
    CONSTRAINT club_pages_key_check CHECK ((key = ANY (ARRAY['about'::text, 'policies'::text])))
);


--
-- Name: departments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.departments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name_ar text DEFAULT ''::text NOT NULL,
    name_en text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: device_tokens; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.device_tokens (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    fcm_token text NOT NULL,
    platform text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT device_tokens_platform_check CHECK ((platform = ANY (ARRAY['android'::text, 'ios'::text])))
);


--
-- Name: notifications_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.notifications ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.notifications_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: permissions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.permissions (
    key text NOT NULL,
    section text NOT NULL,
    module text NOT NULL,
    action text NOT NULL,
    label_en text NOT NULL,
    label_ar text NOT NULL,
    sort integer NOT NULL,
    CONSTRAINT permissions_action_check CHECK ((action = ANY (ARRAY['view'::text, 'create'::text, 'edit'::text, 'delete'::text, 'unlock_place'::text]))),
    CONSTRAINT permissions_check CHECK ((key = ((module || '.'::text) || action))),
    CONSTRAINT permissions_section_check CHECK ((section = ANY (ARRAY['access'::text, 'checklists'::text, 'places'::text, 'staff'::text, 'club'::text])))
);


--
-- Name: refresh_tokens; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.refresh_tokens (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    token_sha256 text NOT NULL,
    family uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    revoked_at timestamp with time zone,
    revoked_reason text,
    CONSTRAINT refresh_tokens_revoked_reason_check CHECK ((revoked_reason = ANY (ARRAY['rotated'::text, 'logout'::text, 'reset'::text, 'reuse'::text])))
);


--
-- Name: report_mail_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.report_mail_log (
    period_start date NOT NULL,
    period_end date NOT NULL,
    department_id uuid,
    recipients text[] NOT NULL,
    status text NOT NULL,
    attempts integer DEFAULT 1 NOT NULL,
    error text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT report_mail_log_status_check CHECK ((status = ANY (ARRAY['claimed'::text, 'sent'::text, 'failed'::text])))
);


--
-- Name: report_mail_recipients; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.report_mail_recipients (
    department_id uuid,
    email text NOT NULL,
    CONSTRAINT report_mail_recipients_email_check CHECK (((email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'::text) AND (length(email) <= 254)))
);


--
-- Name: report_mail_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.report_mail_settings (
    id boolean DEFAULT true NOT NULL,
    frequency text DEFAULT 'off'::text NOT NULL,
    set_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    sender text,
    CONSTRAINT report_mail_settings_frequency_check CHECK ((frequency = ANY (ARRAY['off'::text, 'daily'::text, 'weekly'::text]))),
    CONSTRAINT report_mail_settings_id_check CHECK (id),
    CONSTRAINT report_mail_settings_sender_check CHECK (((sender ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'::text) AND (length(sender) <= 254)))
);


--
-- Name: role_assignable; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.role_assignable (
    role_id uuid NOT NULL,
    assignable_role_id uuid NOT NULL,
    CONSTRAINT role_assignable_check CHECK ((role_id <> assignable_role_id))
);


--
-- Name: role_audit; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.role_audit (
    id bigint NOT NULL,
    at timestamp with time zone DEFAULT now() NOT NULL,
    actor uuid,
    action text NOT NULL,
    role_id uuid,
    target_user uuid,
    before jsonb,
    after jsonb
);


--
-- Name: role_audit_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.role_audit_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: role_audit_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.role_audit_id_seq OWNED BY public.role_audit.id;


--
-- Name: role_departments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.role_departments (
    role_id uuid NOT NULL,
    department_id uuid NOT NULL
);


--
-- Name: role_permissions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.role_permissions (
    role_id uuid NOT NULL,
    permission_key text NOT NULL
);


--
-- Name: sites; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.sites (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name_ar text DEFAULT ''::text NOT NULL,
    name_en text DEFAULT ''::text NOT NULL,
    address text DEFAULT ''::text NOT NULL,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: submission_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.submission_events (
    id bigint NOT NULL,
    submission_id uuid NOT NULL,
    event text NOT NULL,
    actor_id uuid,
    at timestamp with time zone DEFAULT now() NOT NULL,
    note text,
    CONSTRAINT submission_events_event_check CHECK ((event = ANY (ARRAY['created'::text, 'claimed'::text, 'reassigned'::text, 'started'::text, 'submitted'::text, 'follow_up'::text, 'sent_back'::text, 'approved'::text, 'extended'::text, 'deleted'::text])))
);


--
-- Name: submission_events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.submission_events ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.submission_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: sync_refusals; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.sync_refusals (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    assignment_id uuid,
    item_id uuid,
    op text NOT NULL,
    code text NOT NULL,
    message text,
    idempotency_key uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: templates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.templates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title_ar text DEFAULT ''::text NOT NULL,
    title_en text DEFAULT ''::text NOT NULL,
    description_ar text DEFAULT ''::text NOT NULL,
    description_en text DEFAULT ''::text NOT NULL,
    category text DEFAULT 'general'::text NOT NULL,
    items jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    department_id uuid,
    site_id uuid,
    start_time time without time zone,
    end_time time without time zone,
    time_windows jsonb DEFAULT '[]'::jsonb NOT NULL,
    qr_required boolean DEFAULT false NOT NULL,
    qr_code text DEFAULT encode(extensions.gen_random_bytes(16), 'hex'::text) NOT NULL,
    categories jsonb DEFAULT '[]'::jsonb NOT NULL
);


--
-- Name: user_logins; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_logins (
    user_id uuid NOT NULL,
    phone text,
    email text,
    password_hash text NOT NULL,
    failed_count integer DEFAULT 0 NOT NULL,
    locked_until timestamp with time zone,
    password_changed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT user_logins_email_lower CHECK (((email IS NULL) OR (email = lower(email)))),
    CONSTRAINT user_logins_identifier CHECK (((phone IS NOT NULL) OR (email IS NOT NULL))),
    CONSTRAINT user_logins_phone_e164 CHECK (((phone IS NULL) OR (phone ~ '^\+[0-9]{8,15}$'::text)))
);


--
-- Name: role_audit id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_audit ALTER COLUMN id SET DEFAULT nextval('public.role_audit_id_seq'::regclass);


--
-- Name: gateway_keys gateway_keys_pkey; Type: CONSTRAINT; Schema: private; Owner: -
--

ALTER TABLE ONLY private.gateway_keys
    ADD CONSTRAINT gateway_keys_pkey PRIMARY KEY (key_sha256);


--
-- Name: job_runs job_runs_pkey; Type: CONSTRAINT; Schema: private; Owner: -
--

ALTER TABLE ONLY private.job_runs
    ADD CONSTRAINT job_runs_pkey PRIMARY KEY (job, run_date);


--
-- Name: media_purge_log media_purge_log_pkey; Type: CONSTRAINT; Schema: private; Owner: -
--

ALTER TABLE ONLY private.media_purge_log
    ADD CONSTRAINT media_purge_log_pkey PRIMARY KEY (id);


--
-- Name: app_release app_release_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_release
    ADD CONSTRAINT app_release_pkey PRIMARY KEY (id);


--
-- Name: assignment_items assignment_items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignment_items
    ADD CONSTRAINT assignment_items_pkey PRIMARY KEY (id);


--
-- Name: club_location club_location_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.club_location
    ADD CONSTRAINT club_location_pkey PRIMARY KEY (id);


--
-- Name: club_pages club_pages_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.club_pages
    ADD CONSTRAINT club_pages_pkey PRIMARY KEY (key);


--
-- Name: departments departments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.departments
    ADD CONSTRAINT departments_pkey PRIMARY KEY (id);


--
-- Name: device_tokens device_tokens_fcm_token_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_tokens
    ADD CONSTRAINT device_tokens_fcm_token_key UNIQUE (fcm_token);


--
-- Name: device_tokens device_tokens_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_tokens
    ADD CONSTRAINT device_tokens_pkey PRIMARY KEY (id);


--
-- Name: notifications notifications_dedupe_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_dedupe_key_key UNIQUE (dedupe_key);


--
-- Name: notifications notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_pkey PRIMARY KEY (id);


--
-- Name: permissions permissions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.permissions
    ADD CONSTRAINT permissions_pkey PRIMARY KEY (key);


--
-- Name: place_scans place_scans_client_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.place_scans
    ADD CONSTRAINT place_scans_client_id_key UNIQUE (client_id);


--
-- Name: place_scans place_scans_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.place_scans
    ADD CONSTRAINT place_scans_pkey PRIMARY KEY (id);


--
-- Name: profiles profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_pkey PRIMARY KEY (id);


--
-- Name: refresh_tokens refresh_tokens_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.refresh_tokens
    ADD CONSTRAINT refresh_tokens_pkey PRIMARY KEY (id);


--
-- Name: refresh_tokens refresh_tokens_token_sha256_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.refresh_tokens
    ADD CONSTRAINT refresh_tokens_token_sha256_key UNIQUE (token_sha256);


--
-- Name: report_mail_log report_mail_log_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_mail_log
    ADD CONSTRAINT report_mail_log_key UNIQUE NULLS NOT DISTINCT (period_start, period_end, department_id);


--
-- Name: report_mail_recipients report_mail_recipients_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_mail_recipients
    ADD CONSTRAINT report_mail_recipients_key UNIQUE NULLS NOT DISTINCT (department_id, email);


--
-- Name: report_mail_settings report_mail_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_mail_settings
    ADD CONSTRAINT report_mail_settings_pkey PRIMARY KEY (id);


--
-- Name: role_assignable role_assignable_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_assignable
    ADD CONSTRAINT role_assignable_pkey PRIMARY KEY (role_id, assignable_role_id);


--
-- Name: role_audit role_audit_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_audit
    ADD CONSTRAINT role_audit_pkey PRIMARY KEY (id);


--
-- Name: role_departments role_departments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_departments
    ADD CONSTRAINT role_departments_pkey PRIMARY KEY (role_id, department_id);


--
-- Name: role_permissions role_permissions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_permissions
    ADD CONSTRAINT role_permissions_pkey PRIMARY KEY (role_id, permission_key);


--
-- Name: roles roles_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.roles
    ADD CONSTRAINT roles_key_key UNIQUE (key);


--
-- Name: roles roles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.roles
    ADD CONSTRAINT roles_pkey PRIMARY KEY (id);


--
-- Name: round_templates round_templates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.round_templates
    ADD CONSTRAINT round_templates_pkey PRIMARY KEY (id);


--
-- Name: rounds rounds_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rounds
    ADD CONSTRAINT rounds_pkey PRIMARY KEY (id);


--
-- Name: rounds rounds_round_template_id_scheduled_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rounds
    ADD CONSTRAINT rounds_round_template_id_scheduled_date_key UNIQUE (round_template_id, scheduled_date);


--
-- Name: sites sites_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sites
    ADD CONSTRAINT sites_pkey PRIMARY KEY (id);


--
-- Name: submission_events submission_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submission_events
    ADD CONSTRAINT submission_events_pkey PRIMARY KEY (id);


--
-- Name: submissions submissions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_pkey PRIMARY KEY (id);


--
-- Name: sync_refusals sync_refusals_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sync_refusals
    ADD CONSTRAINT sync_refusals_pkey PRIMARY KEY (id);


--
-- Name: sync_refusals sync_refusals_user_id_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sync_refusals
    ADD CONSTRAINT sync_refusals_user_id_idempotency_key_key UNIQUE (user_id, idempotency_key);


--
-- Name: task_groups task_groups_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.task_groups
    ADD CONSTRAINT task_groups_pkey PRIMARY KEY (id);


--
-- Name: templates templates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.templates
    ADD CONSTRAINT templates_pkey PRIMARY KEY (id);


--
-- Name: user_logins user_logins_email_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_logins
    ADD CONSTRAINT user_logins_email_key UNIQUE (email);


--
-- Name: user_logins user_logins_phone_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_logins
    ADD CONSTRAINT user_logins_phone_key UNIQUE (phone);


--
-- Name: user_logins user_logins_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_logins
    ADD CONSTRAINT user_logins_pkey PRIMARY KEY (user_id);


--
-- Name: assignment_items_assignment_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX assignment_items_assignment_idx ON public.assignment_items USING btree (assignment_id, sort_order);


--
-- Name: device_tokens_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX device_tokens_user_idx ON public.device_tokens USING btree (user_id);


--
-- Name: notifications_due_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notifications_due_idx ON public.notifications USING btree (available_at) WHERE (status = ANY (ARRAY['queued'::text, 'claimed'::text]));


--
-- Name: notifications_recipient_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notifications_recipient_idx ON public.notifications USING btree (recipient_id, created_at);


--
-- Name: place_scans_assignment_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX place_scans_assignment_idx ON public.place_scans USING btree (assignment_id, received_at);


--
-- Name: profiles_phone_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX profiles_phone_key ON public.profiles USING btree (phone) WHERE (phone IS NOT NULL);


--
-- Name: refresh_tokens_family_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX refresh_tokens_family_idx ON public.refresh_tokens USING btree (family);


--
-- Name: refresh_tokens_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX refresh_tokens_user_idx ON public.refresh_tokens USING btree (user_id);


--
-- Name: roles_name_en_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX roles_name_en_unique ON public.roles USING btree (lower(name_en));


--
-- Name: submission_events_submission_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX submission_events_submission_idx ON public.submission_events USING btree (submission_id, at);


--
-- Name: submissions_assignee_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX submissions_assignee_date_idx ON public.submissions USING btree (inspector_id, scheduled_date);


--
-- Name: submissions_assignee_ids_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX submissions_assignee_ids_idx ON public.submissions USING gin (assignee_ids);


--
-- Name: submissions_client_id_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX submissions_client_id_key ON public.submissions USING btree (client_id) WHERE (client_id IS NOT NULL);


--
-- Name: submissions_inspector_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX submissions_inspector_id_idx ON public.submissions USING btree (inspector_id);


--
-- Name: submissions_round_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX submissions_round_idx ON public.submissions USING btree (round_id) WHERE (round_id IS NOT NULL);


--
-- Name: submissions_site_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX submissions_site_id_idx ON public.submissions USING btree (site_id);


--
-- Name: submissions_task_group_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX submissions_task_group_idx ON public.submissions USING btree (task_group_id) WHERE (task_group_id IS NOT NULL);


--
-- Name: sync_refusals_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX sync_refusals_created_at ON public.sync_refusals USING btree (created_at DESC);


--
-- Name: templates_qr_code_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX templates_qr_code_key ON public.templates USING btree (qr_code);


--
-- Name: profiles profiles_sync_role; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER profiles_sync_role BEFORE INSERT OR UPDATE OF role, role_id ON public.profiles FOR EACH ROW EXECUTE FUNCTION private.profiles_sync_role();


--
-- Name: round_templates round_templates_places_check; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER round_templates_places_check BEFORE INSERT OR UPDATE OF places ON public.round_templates FOR EACH ROW EXECUTE FUNCTION private.round_template_places_check();


--
-- Name: submissions submissions_log_event; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER submissions_log_event AFTER INSERT OR UPDATE ON public.submissions FOR EACH ROW EXECUTE FUNCTION private.log_submission_event();


--
-- Name: submissions submissions_notify; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER submissions_notify AFTER INSERT OR UPDATE ON public.submissions FOR EACH ROW EXECUTE FUNCTION private.notify_submission_change();


--
-- Name: assignment_items assignment_items_assignment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignment_items
    ADD CONSTRAINT assignment_items_assignment_id_fkey FOREIGN KEY (assignment_id) REFERENCES public.submissions(id) ON DELETE CASCADE;


--
-- Name: club_location club_location_set_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.club_location
    ADD CONSTRAINT club_location_set_by_fkey FOREIGN KEY (set_by) REFERENCES public.profiles(id);


--
-- Name: club_pages club_pages_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.club_pages
    ADD CONSTRAINT club_pages_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: device_tokens device_tokens_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_tokens
    ADD CONSTRAINT device_tokens_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: notifications notifications_assignment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_assignment_id_fkey FOREIGN KEY (assignment_id) REFERENCES public.submissions(id) ON DELETE CASCADE;


--
-- Name: notifications notifications_recipient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_recipient_id_fkey FOREIGN KEY (recipient_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: place_scans place_scans_assignment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.place_scans
    ADD CONSTRAINT place_scans_assignment_id_fkey FOREIGN KEY (assignment_id) REFERENCES public.submissions(id) ON DELETE CASCADE;


--
-- Name: place_scans place_scans_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.place_scans
    ADD CONSTRAINT place_scans_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id);


--
-- Name: profiles profiles_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id);


--
-- Name: profiles profiles_manager_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_manager_id_fkey FOREIGN KEY (manager_id) REFERENCES public.profiles(id);


--
-- Name: profiles profiles_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_role_id_fkey FOREIGN KEY (role_id) REFERENCES public.roles(id);


--
-- Name: refresh_tokens refresh_tokens_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.refresh_tokens
    ADD CONSTRAINT refresh_tokens_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: report_mail_log report_mail_log_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_mail_log
    ADD CONSTRAINT report_mail_log_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id) ON DELETE CASCADE;


--
-- Name: report_mail_recipients report_mail_recipients_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_mail_recipients
    ADD CONSTRAINT report_mail_recipients_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id) ON DELETE CASCADE;


--
-- Name: report_mail_settings report_mail_settings_set_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_mail_settings
    ADD CONSTRAINT report_mail_settings_set_by_fkey FOREIGN KEY (set_by) REFERENCES public.profiles(id);


--
-- Name: role_assignable role_assignable_assignable_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_assignable
    ADD CONSTRAINT role_assignable_assignable_role_id_fkey FOREIGN KEY (assignable_role_id) REFERENCES public.roles(id) ON DELETE CASCADE;


--
-- Name: role_assignable role_assignable_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_assignable
    ADD CONSTRAINT role_assignable_role_id_fkey FOREIGN KEY (role_id) REFERENCES public.roles(id) ON DELETE CASCADE;


--
-- Name: role_departments role_departments_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_departments
    ADD CONSTRAINT role_departments_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id) ON DELETE CASCADE;


--
-- Name: role_departments role_departments_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_departments
    ADD CONSTRAINT role_departments_role_id_fkey FOREIGN KEY (role_id) REFERENCES public.roles(id) ON DELETE CASCADE;


--
-- Name: role_permissions role_permissions_permission_key_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_permissions
    ADD CONSTRAINT role_permissions_permission_key_fkey FOREIGN KEY (permission_key) REFERENCES public.permissions(key);


--
-- Name: role_permissions role_permissions_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_permissions
    ADD CONSTRAINT role_permissions_role_id_fkey FOREIGN KEY (role_id) REFERENCES public.roles(id) ON DELETE CASCADE;


--
-- Name: round_templates round_templates_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.round_templates
    ADD CONSTRAINT round_templates_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: rounds rounds_assignee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rounds
    ADD CONSTRAINT rounds_assignee_id_fkey FOREIGN KEY (assignee_id) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: rounds rounds_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rounds
    ADD CONSTRAINT rounds_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: rounds rounds_round_template_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rounds
    ADD CONSTRAINT rounds_round_template_id_fkey FOREIGN KEY (round_template_id) REFERENCES public.round_templates(id);


--
-- Name: sites sites_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sites
    ADD CONSTRAINT sites_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: submission_events submission_events_submission_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submission_events
    ADD CONSTRAINT submission_events_submission_id_fkey FOREIGN KEY (submission_id) REFERENCES public.submissions(id) ON DELETE CASCADE;


--
-- Name: submissions submissions_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: submissions submissions_extended_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_extended_by_fkey FOREIGN KEY (extended_by) REFERENCES public.profiles(id);


--
-- Name: submissions submissions_inspector_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_inspector_id_fkey FOREIGN KEY (inspector_id) REFERENCES public.profiles(id);


--
-- Name: submissions submissions_reviewed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_reviewed_by_fkey FOREIGN KEY (reviewed_by) REFERENCES public.profiles(id);


--
-- Name: submissions submissions_round_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_round_id_fkey FOREIGN KEY (round_id) REFERENCES public.rounds(id) ON DELETE SET NULL;


--
-- Name: submissions submissions_site_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_site_id_fkey FOREIGN KEY (site_id) REFERENCES public.sites(id);


--
-- Name: submissions submissions_source_template_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_source_template_id_fkey FOREIGN KEY (source_template_id) REFERENCES public.templates(id);


--
-- Name: submissions submissions_task_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_task_group_id_fkey FOREIGN KEY (task_group_id) REFERENCES public.task_groups(id);


--
-- Name: submissions submissions_template_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.submissions
    ADD CONSTRAINT submissions_template_id_fkey FOREIGN KEY (template_id) REFERENCES public.templates(id);


--
-- Name: sync_refusals sync_refusals_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sync_refusals
    ADD CONSTRAINT sync_refusals_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: task_groups task_groups_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.task_groups
    ADD CONSTRAINT task_groups_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: templates templates_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.templates
    ADD CONSTRAINT templates_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: templates templates_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.templates
    ADD CONSTRAINT templates_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.departments(id);


--
-- Name: templates templates_site_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.templates
    ADD CONSTRAINT templates_site_id_fkey FOREIGN KEY (site_id) REFERENCES public.sites(id);


--
-- Name: user_logins user_logins_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_logins
    ADD CONSTRAINT user_logins_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: gateway_keys; Type: ROW SECURITY; Schema: private; Owner: -
--

ALTER TABLE private.gateway_keys ENABLE ROW LEVEL SECURITY;

--
-- Name: app_release; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.app_release ENABLE ROW LEVEL SECURITY;

--
-- Name: assignment_items; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.assignment_items ENABLE ROW LEVEL SECURITY;

--
-- Name: assignment_items assignment_items_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY assignment_items_select ON public.assignment_items FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.submissions s
  WHERE (s.id = assignment_items.assignment_id))));


--
-- Name: club_location; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.club_location ENABLE ROW LEVEL SECURITY;

--
-- Name: club_location club_location_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY club_location_select ON public.club_location FOR SELECT TO authenticated USING (true);


--
-- Name: club_pages; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.club_pages ENABLE ROW LEVEL SECURITY;

--
-- Name: club_pages club_pages_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY club_pages_select ON public.club_pages FOR SELECT TO authenticated USING (true);


--
-- Name: departments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.departments ENABLE ROW LEVEL SECURITY;

--
-- Name: departments departments_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY departments_delete ON public.departments FOR DELETE TO authenticated USING (( SELECT public.has_permission('departments.delete'::text) AS has_permission));


--
-- Name: departments departments_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY departments_insert ON public.departments FOR INSERT TO authenticated WITH CHECK (( SELECT public.has_permission('departments.create'::text) AS has_permission));


--
-- Name: departments departments_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY departments_select ON public.departments FOR SELECT USING ((auth.uid() IS NOT NULL));


--
-- Name: departments departments_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY departments_update ON public.departments FOR UPDATE TO authenticated USING (( SELECT public.has_permission('departments.edit'::text) AS has_permission)) WITH CHECK (( SELECT public.has_permission('departments.edit'::text) AS has_permission));


--
-- Name: device_tokens; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.device_tokens ENABLE ROW LEVEL SECURITY;

--
-- Name: device_tokens device_tokens_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY device_tokens_own ON public.device_tokens USING ((user_id = auth.uid())) WITH CHECK ((user_id = auth.uid()));


--
-- Name: notifications; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

--
-- Name: permissions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.permissions ENABLE ROW LEVEL SECURITY;

--
-- Name: permissions permissions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY permissions_select ON public.permissions FOR SELECT TO authenticated USING (true);


--
-- Name: place_scans; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.place_scans ENABLE ROW LEVEL SECURITY;

--
-- Name: place_scans place_scans_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY place_scans_select ON public.place_scans FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.submissions s
  WHERE (s.id = place_scans.assignment_id))));


--
-- Name: profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles profiles_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY profiles_select ON public.profiles FOR SELECT TO authenticated USING (((id = ( SELECT auth.uid() AS uid)) OR (( SELECT public.has_permission('users.view'::text) AS has_permission) AND private.can_see_staff(id))));


--
-- Name: profiles profiles_update_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY profiles_update_self ON public.profiles FOR UPDATE USING ((id = auth.uid())) WITH CHECK ((id = auth.uid()));


--
-- Name: refresh_tokens; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.refresh_tokens ENABLE ROW LEVEL SECURITY;

--
-- Name: report_mail_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.report_mail_log ENABLE ROW LEVEL SECURITY;

--
-- Name: report_mail_log report_mail_log_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY report_mail_log_select ON public.report_mail_log FOR SELECT TO authenticated USING (public.has_permission('club_settings.view'::text));


--
-- Name: report_mail_recipients; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.report_mail_recipients ENABLE ROW LEVEL SECURITY;

--
-- Name: report_mail_recipients report_mail_recipients_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY report_mail_recipients_select ON public.report_mail_recipients FOR SELECT TO authenticated USING (public.has_permission('club_settings.view'::text));


--
-- Name: report_mail_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.report_mail_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: report_mail_settings report_mail_settings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY report_mail_settings_select ON public.report_mail_settings FOR SELECT TO authenticated USING (public.has_permission('club_settings.view'::text));


--
-- Name: role_assignable; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.role_assignable ENABLE ROW LEVEL SECURITY;

--
-- Name: role_assignable role_assignable_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY role_assignable_select ON public.role_assignable FOR SELECT TO authenticated USING (true);


--
-- Name: role_audit; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.role_audit ENABLE ROW LEVEL SECURITY;

--
-- Name: role_audit role_audit_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY role_audit_select ON public.role_audit FOR SELECT TO authenticated USING (( SELECT public.has_permission('roles.view'::text) AS has_permission));


--
-- Name: role_departments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.role_departments ENABLE ROW LEVEL SECURITY;

--
-- Name: role_departments role_departments_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY role_departments_select ON public.role_departments FOR SELECT TO authenticated USING (true);


--
-- Name: role_permissions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.role_permissions ENABLE ROW LEVEL SECURITY;

--
-- Name: role_permissions role_permissions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY role_permissions_select ON public.role_permissions FOR SELECT TO authenticated USING (true);


--
-- Name: roles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.roles ENABLE ROW LEVEL SECURITY;

--
-- Name: roles roles_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY roles_select ON public.roles FOR SELECT TO authenticated USING (true);


--
-- Name: round_templates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.round_templates ENABLE ROW LEVEL SECURITY;

--
-- Name: round_templates round_templates_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY round_templates_delete ON public.round_templates FOR DELETE TO authenticated USING (( SELECT public.has_permission('planner.delete'::text) AS has_permission));


--
-- Name: round_templates round_templates_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY round_templates_insert ON public.round_templates FOR INSERT TO authenticated WITH CHECK (( SELECT public.has_permission('planner.create'::text) AS has_permission));


--
-- Name: round_templates round_templates_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY round_templates_select ON public.round_templates FOR SELECT TO authenticated USING (true);


--
-- Name: round_templates round_templates_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY round_templates_update ON public.round_templates FOR UPDATE TO authenticated USING (( SELECT public.has_permission('planner.edit'::text) AS has_permission)) WITH CHECK (( SELECT public.has_permission('planner.edit'::text) AS has_permission));


--
-- Name: rounds; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rounds ENABLE ROW LEVEL SECURITY;

--
-- Name: rounds rounds_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY rounds_select ON public.rounds FOR SELECT TO authenticated USING ((( SELECT public.has_permission('planner.view'::text) AS has_permission) OR (EXISTS ( SELECT 1
   FROM public.submissions s
  WHERE ((s.round_id = rounds.id) AND ((s.inspector_id = ( SELECT auth.uid() AS uid)) OR (( SELECT auth.uid() AS uid) = ANY (s.assignee_ids))))))));


--
-- Name: sites; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.sites ENABLE ROW LEVEL SECURITY;

--
-- Name: sites sites_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY sites_delete ON public.sites FOR DELETE TO authenticated USING (( SELECT public.has_permission('places.delete'::text) AS has_permission));


--
-- Name: sites sites_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY sites_insert ON public.sites FOR INSERT TO authenticated WITH CHECK (( SELECT public.has_permission('places.create'::text) AS has_permission));


--
-- Name: sites sites_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY sites_select ON public.sites FOR SELECT USING ((auth.uid() IS NOT NULL));


--
-- Name: sites sites_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY sites_update ON public.sites FOR UPDATE TO authenticated USING (( SELECT public.has_permission('places.edit'::text) AS has_permission)) WITH CHECK (( SELECT public.has_permission('places.edit'::text) AS has_permission));


--
-- Name: submission_events; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.submission_events ENABLE ROW LEVEL SECURITY;

--
-- Name: submission_events submission_events_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY submission_events_select ON public.submission_events FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.submissions s
  WHERE (s.id = submission_events.submission_id))));


--
-- Name: submissions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.submissions ENABLE ROW LEVEL SECURITY;

--
-- Name: submissions submissions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY submissions_select ON public.submissions FOR SELECT TO authenticated USING (((deleted_at IS NULL) AND ((inspector_id = ( SELECT auth.uid() AS uid)) OR (( SELECT auth.uid() AS uid) = ANY (assignee_ids)) OR (created_by = ( SELECT auth.uid() AS uid)) OR (( SELECT public.has_permission('checklists.view'::text) AS has_permission) AND ((( SELECT (private.my_role()).scope AS scope) = 'all'::text) OR private.can_see_submission(inspector_id, assignee_ids, template_id, source_template_id))))));


--
-- Name: sync_refusals; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.sync_refusals ENABLE ROW LEVEL SECURITY;

--
-- Name: sync_refusals sync_refusals_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY sync_refusals_select ON public.sync_refusals FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR (( SELECT public.has_permission('checklists.view'::text) AS has_permission) AND private.can_see_user(user_id))));


--
-- Name: task_groups; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.task_groups ENABLE ROW LEVEL SECURITY;

--
-- Name: task_groups task_groups_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY task_groups_select ON public.task_groups FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.submissions s
  WHERE (s.task_group_id = task_groups.id))));


--
-- Name: templates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.templates ENABLE ROW LEVEL SECURITY;

--
-- Name: templates templates_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY templates_delete ON public.templates FOR DELETE TO authenticated USING (( SELECT public.has_permission('places.delete'::text) AS has_permission));


--
-- Name: templates templates_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY templates_insert ON public.templates FOR INSERT TO authenticated WITH CHECK (( SELECT public.has_permission('places.create'::text) AS has_permission));


--
-- Name: templates templates_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY templates_select ON public.templates FOR SELECT TO authenticated USING (((department_id IS NULL) OR (department_id = ( SELECT public.current_department_id() AS current_department_id)) OR ( SELECT public.has_permission('places.edit'::text) AS has_permission) OR private.can_see_department(department_id)));


--
-- Name: templates templates_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY templates_update ON public.templates FOR UPDATE TO authenticated USING (( SELECT public.has_permission('places.edit'::text) AS has_permission)) WITH CHECK (( SELECT public.has_permission('places.edit'::text) AS has_permission));


--
-- Name: user_logins; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_logins ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA private; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA private TO authenticated;
GRANT USAGE ON SCHEMA private TO anon;
GRANT USAGE ON SCHEMA private TO service_role;


--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION assignable_role_ids(); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.assignable_role_ids() FROM PUBLIC;


--
-- Name: FUNCTION can_see_department(p_department_id uuid); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.can_see_department(p_department_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION private.can_see_department(p_department_id uuid) TO authenticated;


--
-- Name: FUNCTION can_see_staff(p_user_id uuid); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.can_see_staff(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION private.can_see_staff(p_user_id uuid) TO authenticated;


--
-- Name: FUNCTION can_see_submission(p_inspector_id uuid, p_assignee_ids uuid[], p_template_id uuid, p_source_template_id uuid); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.can_see_submission(p_inspector_id uuid, p_assignee_ids uuid[], p_template_id uuid, p_source_template_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION private.can_see_submission(p_inspector_id uuid, p_assignee_ids uuid[], p_template_id uuid, p_source_template_id uuid) TO authenticated;


--
-- Name: FUNCTION can_see_user(p_user_id uuid); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.can_see_user(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION private.can_see_user(p_user_id uuid) TO authenticated;


--
-- Name: FUNCTION check_assignees(p_ids uuid[]); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.check_assignees(p_ids uuid[]) FROM PUBLIC;


--
-- Name: FUNCTION claim_assignment(p_assignment_id uuid); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.claim_assignment(p_assignment_id uuid) FROM PUBLIC;


--
-- Name: FUNCTION copy_auth_logins(); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.copy_auth_logins() FROM PUBLIC;


--
-- Name: FUNCTION create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_ids uuid[], p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text, p_end_date date); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_ids uuid[], p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text, p_end_date date) FROM PUBLIC;


--
-- Name: FUNCTION enqueue_notification(p_recipient uuid, p_event text, p_assignment uuid, p_key text, p_params jsonb); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.enqueue_notification(p_recipient uuid, p_event text, p_assignment uuid, p_key text, p_params jsonb) FROM PUBLIC;


--
-- Name: FUNCTION log_submission_event(); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.log_submission_event() FROM PUBLIC;


--
-- Name: TABLE roles; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.roles TO service_role;
GRANT SELECT ON TABLE public.roles TO authenticated;


--
-- Name: FUNCTION my_role(); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.my_role() FROM PUBLIC;
GRANT ALL ON FUNCTION private.my_role() TO authenticated;


--
-- Name: FUNCTION notify_submission_change(); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.notify_submission_change() FROM PUBLIC;


--
-- Name: FUNCTION place_items(p_items jsonb, p_categories jsonb, p_keep jsonb); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.place_items(p_items jsonb, p_categories jsonb, p_keep jsonb) FROM PUBLIC;


--
-- Name: FUNCTION place_qr_hash(p_template_id uuid); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.place_qr_hash(p_template_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION private.place_qr_hash(p_template_id uuid) TO authenticated;
GRANT ALL ON FUNCTION private.place_qr_hash(p_template_id uuid) TO service_role;


--
-- Name: FUNCTION profiles_sync_role(); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.profiles_sync_role() FROM PUBLIC;


--
-- Name: FUNCTION require(p_key text); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.require(p_key text) FROM PUBLIC;


--
-- Name: FUNCTION require_gateway_key(); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.require_gateway_key() FROM PUBLIC;
GRANT ALL ON FUNCTION private.require_gateway_key() TO anon;
GRANT ALL ON FUNCTION private.require_gateway_key() TO authenticated;
GRANT ALL ON FUNCTION private.require_gateway_key() TO service_role;


--
-- Name: FUNCTION require_in_scope(p_assignment_id uuid); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.require_in_scope(p_assignment_id uuid) FROM PUBLIC;


--
-- Name: FUNCTION role_snapshot(p_role_id uuid); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.role_snapshot(p_role_id uuid) FROM PUBLIC;


--
-- Name: FUNCTION round_workers(p_owner uuid, p_assignees uuid[]); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.round_workers(p_owner uuid, p_assignees uuid[]) FROM PUBLIC;


--
-- Name: FUNCTION save_role(p_role_id uuid, p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.save_role(p_role_id uuid, p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) FROM PUBLIC;


--
-- Name: FUNCTION submission_department(p_template_id uuid, p_source_template_id uuid, p_inspector_id uuid, p_assignee_ids uuid[]); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.submission_department(p_template_id uuid, p_source_template_id uuid, p_inspector_id uuid, p_assignee_ids uuid[]) FROM PUBLIC;


--
-- Name: FUNCTION user_has_permission(p_user_id uuid, p_key text); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.user_has_permission(p_user_id uuid, p_key text) FROM PUBLIC;


--
-- Name: FUNCTION user_open_checklists(p_user_id uuid); Type: ACL; Schema: private; Owner: -
--

REVOKE ALL ON FUNCTION private.user_open_checklists(p_user_id uuid) FROM PUBLIC;


--
-- Name: FUNCTION admin_staff_list(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_staff_list() FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_staff_list() TO authenticated;
GRANT ALL ON FUNCTION public.admin_staff_list() TO service_role;


--
-- Name: FUNCTION answer_ok(p_correct jsonb, p_answer text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.answer_ok(p_correct jsonb, p_answer text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.answer_ok(p_correct jsonb, p_answer text) TO authenticated;
GRANT ALL ON FUNCTION public.answer_ok(p_correct jsonb, p_answer text) TO service_role;


--
-- Name: FUNCTION app_release(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_release() FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_release() TO anon;
GRANT ALL ON FUNCTION public.app_release() TO authenticated;
GRANT ALL ON FUNCTION public.app_release() TO service_role;


--
-- Name: FUNCTION approve_assignment(p_assignment_id uuid, p_score integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.approve_assignment(p_assignment_id uuid, p_score integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.approve_assignment(p_assignment_id uuid, p_score integer) TO authenticated;
GRANT ALL ON FUNCTION public.approve_assignment(p_assignment_id uuid, p_score integer) TO service_role;


--
-- Name: FUNCTION assign_role(p_user_id uuid, p_role_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.assign_role(p_user_id uuid, p_role_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.assign_role(p_user_id uuid, p_role_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.assign_role(p_user_id uuid, p_role_id uuid) TO service_role;


--
-- Name: FUNCTION attach_item_photo(p_item_id uuid, p_storage_path text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.attach_item_photo(p_item_id uuid, p_storage_path text) TO authenticated;
GRANT ALL ON FUNCTION public.attach_item_photo(p_item_id uuid, p_storage_path text) TO service_role;


--
-- Name: FUNCTION cairo_now(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.cairo_now() TO anon;
GRANT ALL ON FUNCTION public.cairo_now() TO authenticated;
GRANT ALL ON FUNCTION public.cairo_now() TO service_role;


--
-- Name: FUNCTION cairo_now_minute(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.cairo_now_minute() TO anon;
GRANT ALL ON FUNCTION public.cairo_now_minute() TO authenticated;
GRANT ALL ON FUNCTION public.cairo_now_minute() TO service_role;


--
-- Name: FUNCTION cairo_raw_now(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.cairo_raw_now() TO anon;
GRANT ALL ON FUNCTION public.cairo_raw_now() TO authenticated;
GRANT ALL ON FUNCTION public.cairo_raw_now() TO service_role;


--
-- Name: FUNCTION can_assign_role(p_role_id uuid, p_department_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_assign_role(p_role_id uuid, p_department_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_assign_role(p_role_id uuid, p_department_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_assign_role(p_role_id uuid, p_department_id uuid) TO service_role;


--
-- Name: FUNCTION can_manage_user(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_manage_user(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_manage_user(p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.can_manage_user(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION claim_job_run(p_job text, p_day date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.claim_job_run(p_job text, p_day date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.claim_job_run(p_job text, p_day date) TO service_role;


--
-- Name: FUNCTION claim_media_purge(p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.claim_media_purge(p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.claim_media_purge(p_limit integer) TO service_role;


--
-- Name: TABLE notifications; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.notifications TO service_role;


--
-- Name: FUNCTION claim_notifications(p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.claim_notifications(p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.claim_notifications(p_limit integer) TO service_role;


--
-- Name: FUNCTION claim_report_mail(p_start date, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.claim_report_mail(p_start date, p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.claim_report_mail(p_start date, p_end date) TO service_role;


--
-- Name: FUNCTION complete_password_change(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.complete_password_change() TO authenticated;
GRANT ALL ON FUNCTION public.complete_password_change() TO service_role;


--
-- Name: FUNCTION create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_id uuid, p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_id uuid, p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_id uuid, p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text) TO authenticated;
GRANT ALL ON FUNCTION public.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_id uuid, p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text) TO service_role;


--
-- Name: FUNCTION create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_ids uuid[], p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text, p_end_date date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_ids uuid[], p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text, p_end_date date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_ids uuid[], p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text, p_end_date date) TO authenticated;
GRANT ALL ON FUNCTION public.create_assignment(p_title_en text, p_title_ar text, p_site_id uuid, p_assignee_ids uuid[], p_scheduled_date date, p_window_start time without time zone, p_window_end time without time zone, p_items jsonb, p_source_template_id uuid, p_client_id uuid, p_task_note text, p_end_date date) TO service_role;


--
-- Name: FUNCTION create_role(p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_role(p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_role(p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) TO authenticated;
GRANT ALL ON FUNCTION public.create_role(p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) TO service_role;


--
-- Name: FUNCTION create_task_group(p_title_en text, p_title_ar text, p_places jsonb, p_assignee_ids uuid[], p_scheduled_date date, p_end_date date, p_task_note text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_task_group(p_title_en text, p_title_ar text, p_places jsonb, p_assignee_ids uuid[], p_scheduled_date date, p_end_date date, p_task_note text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_task_group(p_title_en text, p_title_ar text, p_places jsonb, p_assignee_ids uuid[], p_scheduled_date date, p_end_date date, p_task_note text) TO authenticated;
GRANT ALL ON FUNCTION public.create_task_group(p_title_en text, p_title_ar text, p_places jsonb, p_assignee_ids uuid[], p_scheduled_date date, p_end_date date, p_task_note text) TO service_role;


--
-- Name: FUNCTION current_department_id(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.current_department_id() TO anon;
GRANT ALL ON FUNCTION public.current_department_id() TO authenticated;
GRANT ALL ON FUNCTION public.current_department_id() TO service_role;


--
-- Name: FUNCTION "current_role"(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public."current_role"() TO anon;
GRANT ALL ON FUNCTION public."current_role"() TO authenticated;
GRANT ALL ON FUNCTION public."current_role"() TO service_role;


--
-- Name: FUNCTION delete_assignment(p_assignment_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_assignment(p_assignment_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_assignment(p_assignment_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.delete_assignment(p_assignment_id uuid) TO service_role;


--
-- Name: FUNCTION delete_role(p_role_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_role(p_role_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_role(p_role_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.delete_role(p_role_id uuid) TO service_role;


--
-- Name: FUNCTION delete_round_template(p_template_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_round_template(p_template_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_round_template(p_template_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.delete_round_template(p_template_id uuid) TO service_role;


--
-- Name: FUNCTION delete_user(p_user_id uuid, p_confirm_name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_user(p_user_id uuid, p_confirm_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_user(p_user_id uuid, p_confirm_name text) TO authenticated;
GRANT ALL ON FUNCTION public.delete_user(p_user_id uuid, p_confirm_name text) TO service_role;


--
-- Name: FUNCTION delete_user_preview(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_user_preview(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_user_preview(p_user_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.delete_user_preview(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION enqueue_due_notifications(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.enqueue_due_notifications() FROM PUBLIC;
GRANT ALL ON FUNCTION public.enqueue_due_notifications() TO service_role;


--
-- Name: FUNCTION extend_assignment(p_assignment_id uuid, p_new_deadline timestamp with time zone, p_note text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.extend_assignment(p_assignment_id uuid, p_new_deadline timestamp with time zone, p_note text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.extend_assignment(p_assignment_id uuid, p_new_deadline timestamp with time zone, p_note text) TO authenticated;
GRANT ALL ON FUNCTION public.extend_assignment(p_assignment_id uuid, p_new_deadline timestamp with time zone, p_note text) TO service_role;


--
-- Name: FUNCTION finish_media_purge(p_items jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.finish_media_purge(p_items jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.finish_media_purge(p_items jsonb) TO service_role;


--
-- Name: FUNCTION handle_new_user(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.handle_new_user() TO anon;
GRANT ALL ON FUNCTION public.handle_new_user() TO authenticated;
GRANT ALL ON FUNCTION public.handle_new_user() TO service_role;


--
-- Name: FUNCTION has_permission(p_key text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.has_permission(p_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.has_permission(p_key text) TO authenticated;
GRANT ALL ON FUNCTION public.has_permission(p_key text) TO service_role;


--
-- Name: FUNCTION mark_item_done(p_item_id uuid, p_note text, p_answer text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.mark_item_done(p_item_id uuid, p_note text, p_answer text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.mark_item_done(p_item_id uuid, p_note text, p_answer text) TO authenticated;
GRANT ALL ON FUNCTION public.mark_item_done(p_item_id uuid, p_note text, p_answer text) TO service_role;


--
-- Name: FUNCTION media_storage_bytes(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.media_storage_bytes() FROM PUBLIC;
GRANT ALL ON FUNCTION public.media_storage_bytes() TO authenticated;
GRANT ALL ON FUNCTION public.media_storage_bytes() TO service_role;


--
-- Name: FUNCTION my_access(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_access() FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_access() TO authenticated;
GRANT ALL ON FUNCTION public.my_access() TO service_role;


--
-- Name: FUNCTION purge_housekeeping(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.purge_housekeeping() FROM PUBLIC;
GRANT ALL ON FUNCTION public.purge_housekeeping() TO service_role;


--
-- Name: FUNCTION record_place_scan(p_assignment_id uuid, p_code text, p_scanned_at timestamp with time zone, p_client_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.record_place_scan(p_assignment_id uuid, p_code text, p_scanned_at timestamp with time zone, p_client_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.record_place_scan(p_assignment_id uuid, p_code text, p_scanned_at timestamp with time zone, p_client_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.record_place_scan(p_assignment_id uuid, p_code text, p_scanned_at timestamp with time zone, p_client_id uuid) TO service_role;


--
-- Name: FUNCTION record_sync_refusal(p_op text, p_code text, p_message text, p_assignment_id uuid, p_item_id uuid, p_idempotency_key uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.record_sync_refusal(p_op text, p_code text, p_message text, p_assignment_id uuid, p_item_id uuid, p_idempotency_key uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.record_sync_refusal(p_op text, p_code text, p_message text, p_assignment_id uuid, p_item_id uuid, p_idempotency_key uuid) TO authenticated;
GRANT ALL ON FUNCTION public.record_sync_refusal(p_op text, p_code text, p_message text, p_assignment_id uuid, p_item_id uuid, p_idempotency_key uuid) TO service_role;


--
-- Name: FUNCTION register_device_token(p_token text, p_platform text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.register_device_token(p_token text, p_platform text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.register_device_token(p_token text, p_platform text) TO authenticated;
GRANT ALL ON FUNCTION public.register_device_token(p_token text, p_platform text) TO service_role;


--
-- Name: FUNCTION reject_items(p_assignment_id uuid, p_item_ids uuid[], p_reason text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.reject_items(p_assignment_id uuid, p_item_ids uuid[], p_reason text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reject_items(p_assignment_id uuid, p_item_ids uuid[], p_reason text) TO authenticated;
GRANT ALL ON FUNCTION public.reject_items(p_assignment_id uuid, p_item_ids uuid[], p_reason text) TO service_role;


--
-- Name: FUNCTION replace_place_qr(p_template_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.replace_place_qr(p_template_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.replace_place_qr(p_template_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.replace_place_qr(p_template_id uuid) TO service_role;


--
-- Name: FUNCTION schedule_rounds(p_plan jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.schedule_rounds(p_plan jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.schedule_rounds(p_plan jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.schedule_rounds(p_plan jsonb) TO service_role;


--
-- Name: FUNCTION set_club_location(p_lat numeric, p_lng numeric, p_radius_m integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_club_location(p_lat numeric, p_lng numeric, p_radius_m integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_club_location(p_lat numeric, p_lng numeric, p_radius_m integer) TO authenticated;
GRANT ALL ON FUNCTION public.set_club_location(p_lat numeric, p_lng numeric, p_radius_m integer) TO service_role;


--
-- Name: FUNCTION set_club_page(p_key text, p_body_en text, p_body_ar text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_club_page(p_key text, p_body_en text, p_body_ar text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_club_page(p_key text, p_body_en text, p_body_ar text) TO authenticated;
GRANT ALL ON FUNCTION public.set_club_page(p_key text, p_body_en text, p_body_ar text) TO service_role;


--
-- Name: FUNCTION set_locale(p_locale text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_locale(p_locale text) TO authenticated;
GRANT ALL ON FUNCTION public.set_locale(p_locale text) TO service_role;


--
-- Name: FUNCTION set_report_mail(p_frequency text, p_sender text, p_recipients jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_report_mail(p_frequency text, p_sender text, p_recipients jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_report_mail(p_frequency text, p_sender text, p_recipients jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.set_report_mail(p_frequency text, p_sender text, p_recipients jsonb) TO service_role;


--
-- Name: FUNCTION set_user_access(p_user_id uuid, p_access text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_user_access(p_user_id uuid, p_access text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_user_access(p_user_id uuid, p_access text) TO authenticated;
GRANT ALL ON FUNCTION public.set_user_access(p_user_id uuid, p_access text) TO service_role;


--
-- Name: FUNCTION set_user_department(target_user_id uuid, new_department_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_user_department(target_user_id uuid, new_department_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_user_department(target_user_id uuid, new_department_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.set_user_department(target_user_id uuid, new_department_id uuid) TO service_role;


--
-- Name: FUNCTION set_user_manager(target_user_id uuid, new_manager_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_user_manager(target_user_id uuid, new_manager_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_user_manager(target_user_id uuid, new_manager_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.set_user_manager(target_user_id uuid, new_manager_id uuid) TO service_role;


--
-- Name: FUNCTION set_user_role(target_user_id uuid, new_role text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_user_role(target_user_id uuid, new_role text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_user_role(target_user_id uuid, new_role text) TO authenticated;
GRANT ALL ON FUNCTION public.set_user_role(target_user_id uuid, new_role text) TO service_role;


--
-- Name: FUNCTION submit_assignment(p_assignment_id uuid, p_signature_path text, p_completed_at timestamp with time zone, p_note text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.submit_assignment(p_assignment_id uuid, p_signature_path text, p_completed_at timestamp with time zone, p_note text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.submit_assignment(p_assignment_id uuid, p_signature_path text, p_completed_at timestamp with time zone, p_note text) TO authenticated;
GRANT ALL ON FUNCTION public.submit_assignment(p_assignment_id uuid, p_signature_path text, p_completed_at timestamp with time zone, p_note text) TO service_role;


--
-- Name: FUNCTION template_current_window(p_template_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.template_current_window(p_template_id uuid) TO anon;
GRANT ALL ON FUNCTION public.template_current_window(p_template_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.template_current_window(p_template_id uuid) TO service_role;


--
-- Name: FUNCTION template_window_open(p_template_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.template_window_open(p_template_id uuid) TO anon;
GRANT ALL ON FUNCTION public.template_window_open(p_template_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.template_window_open(p_template_id uuid) TO service_role;


--
-- Name: FUNCTION unlock_place(p_assignment_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.unlock_place(p_assignment_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.unlock_place(p_assignment_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.unlock_place(p_assignment_id uuid) TO service_role;


--
-- Name: FUNCTION unregister_device_token(p_token text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.unregister_device_token(p_token text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.unregister_device_token(p_token text) TO authenticated;
GRANT ALL ON FUNCTION public.unregister_device_token(p_token text) TO service_role;


--
-- Name: FUNCTION update_role(p_role_id uuid, p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.update_role(p_role_id uuid, p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.update_role(p_role_id uuid, p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) TO authenticated;
GRANT ALL ON FUNCTION public.update_role(p_role_id uuid, p_name_en text, p_name_ar text, p_scope text, p_permissions text[], p_department_ids uuid[], p_assignable_role_ids uuid[]) TO service_role;


--
-- Name: TABLE app_release; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.app_release TO service_role;


--
-- Name: TABLE assignment_items; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.assignment_items TO anon;
GRANT ALL ON TABLE public.assignment_items TO authenticated;
GRANT ALL ON TABLE public.assignment_items TO service_role;


--
-- Name: TABLE place_scans; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.place_scans TO service_role;
GRANT SELECT ON TABLE public.place_scans TO authenticated;


--
-- Name: TABLE profiles; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.profiles TO service_role;


--
-- Name: COLUMN profiles.id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(id) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.name; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(name),UPDATE(name) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.email; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(email) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.role; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(role) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.created_at; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(created_at) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.department_id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(department_id) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.manager_id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(manager_id) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.phone; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(phone) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.active; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(active) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.must_change_password; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(must_change_password) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.locale; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(locale),UPDATE(locale) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.role_id; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(role_id) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.platform_access; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(platform_access) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.deleted_at; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(deleted_at) ON TABLE public.profiles TO authenticated;


--
-- Name: TABLE round_templates; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE public.round_templates TO authenticated;
GRANT ALL ON TABLE public.round_templates TO service_role;


--
-- Name: TABLE rounds; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,MAINTAIN ON TABLE public.rounds TO authenticated;
GRANT ALL ON TABLE public.rounds TO service_role;


--
-- Name: TABLE submissions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.submissions TO authenticated;
GRANT ALL ON TABLE public.submissions TO service_role;


--
-- Name: TABLE task_groups; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.task_groups TO service_role;
GRANT SELECT ON TABLE public.task_groups TO authenticated;


--
-- Name: TABLE assignments_v; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,MAINTAIN ON TABLE public.assignments_v TO authenticated;
GRANT ALL ON TABLE public.assignments_v TO service_role;


--
-- Name: TABLE club_location; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.club_location TO service_role;
GRANT SELECT ON TABLE public.club_location TO authenticated;


--
-- Name: TABLE club_pages; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.club_pages TO service_role;
GRANT SELECT ON TABLE public.club_pages TO authenticated;


--
-- Name: TABLE departments; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.departments TO anon;
GRANT ALL ON TABLE public.departments TO authenticated;
GRANT ALL ON TABLE public.departments TO service_role;


--
-- Name: TABLE device_tokens; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.device_tokens TO anon;
GRANT ALL ON TABLE public.device_tokens TO authenticated;
GRANT ALL ON TABLE public.device_tokens TO service_role;


--
-- Name: SEQUENCE notifications_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.notifications_id_seq TO anon;
GRANT ALL ON SEQUENCE public.notifications_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.notifications_id_seq TO service_role;


--
-- Name: TABLE permissions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.permissions TO service_role;
GRANT SELECT ON TABLE public.permissions TO authenticated;


--
-- Name: TABLE refresh_tokens; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.refresh_tokens TO service_role;


--
-- Name: TABLE report_mail_log; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.report_mail_log TO service_role;
GRANT SELECT ON TABLE public.report_mail_log TO authenticated;


--
-- Name: TABLE report_mail_recipients; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.report_mail_recipients TO service_role;
GRANT SELECT ON TABLE public.report_mail_recipients TO authenticated;


--
-- Name: TABLE report_mail_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.report_mail_settings TO service_role;
GRANT SELECT ON TABLE public.report_mail_settings TO authenticated;


--
-- Name: TABLE role_assignable; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.role_assignable TO service_role;
GRANT SELECT ON TABLE public.role_assignable TO authenticated;


--
-- Name: TABLE role_audit; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.role_audit TO service_role;
GRANT SELECT ON TABLE public.role_audit TO authenticated;


--
-- Name: SEQUENCE role_audit_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.role_audit_id_seq TO service_role;


--
-- Name: TABLE role_departments; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.role_departments TO service_role;
GRANT SELECT ON TABLE public.role_departments TO authenticated;


--
-- Name: TABLE role_permissions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.role_permissions TO service_role;
GRANT SELECT ON TABLE public.role_permissions TO authenticated;


--
-- Name: TABLE sites; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.sites TO anon;
GRANT ALL ON TABLE public.sites TO authenticated;
GRANT ALL ON TABLE public.sites TO service_role;


--
-- Name: TABLE submission_events; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.submission_events TO service_role;
GRANT SELECT ON TABLE public.submission_events TO authenticated;


--
-- Name: SEQUENCE submission_events_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.submission_events_id_seq TO anon;
GRANT ALL ON SEQUENCE public.submission_events_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.submission_events_id_seq TO service_role;


--
-- Name: TABLE sync_refusals; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.sync_refusals TO service_role;
GRANT SELECT ON TABLE public.sync_refusals TO authenticated;


--
-- Name: TABLE templates; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.templates TO anon;
GRANT ALL ON TABLE public.templates TO authenticated;
GRANT ALL ON TABLE public.templates TO service_role;


--
-- Name: TABLE user_logins; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.user_logins TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- PostgreSQL database dump complete
--



-- =====================================================================
-- After the schema: the evidence bucket and the migration history.
-- =====================================================================

-- Private bucket for photos, videos and signatures. Only the API reads and
-- writes it, with signed links; no client storage policies on purpose.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('checklist-media', 'checklist-media', false, 5242880,
        array['image/jpeg', 'image/png', 'video/mp4'])
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- Tell the Supabase CLI this database already has every migration, so a
-- later `supabase db push` only runs the new ones.
create schema if not exists supabase_migrations;
create table if not exists supabase_migrations.schema_migrations (
  version text primary key,
  statements text[],
  name text
);
insert into supabase_migrations.schema_migrations (version, name) values
  ('20260923105225', 'restore_role_guards'),
  ('20260923131847', 'task_submit_reject_notes'),
  ('20260923153041', 'sync_refusals'),
  ('20260923181236', 'club_pages'),
  ('20260927120135', 'multi_assignee_period_events'),
  ('20260927124006', 'evidence_bucket_limits'),
  ('20260927140609', 'own_auth'),
  ('20260929123420', 'reject_reason_required'),
  ('20260929123424', 'club_location'),
  ('20260929125516', 'custom_roles'),
  ('20260929125625', 'permission_checks'),
  ('20260929162634', 'assign_any_ticked_role'),
  ('20261012104447', 'push_notifications'),
  ('20261012182709', 'report_mail'),
  ('20261012184058', 'report_mail_sender'),
  ('20261012184715', 'report_mail_where'),
  ('20261012185436', 'report_mail_all'),
  ('20261013140021', 'report_mail_sender_optional'),
  ('20261018124834', 'f01_private_evidence_bucket'),
  ('20261018124905', 'f02_no_direct_checklist_writes'),
  ('20261018124916', 'f03_profiles_phone_private'),
  ('20261018140341', 'f11_app_release'),
  ('20261018140404', 'f04_data_api_gate'),
  ('20261018140514', 'f04_data_api_gate_detail'),
  ('20261027095640', 'review04_reject_items_status'),
  ('20261028123023', 'qr_places'),
  ('20261028140223', 'task_walk_order'),
  ('20261112131629', 'report_mail_scope'),
  ('20261112135440', 'place_periods_opens_at'),
  ('20261118125812', 'assign_in_department_creator_sees'),
  ('20261119121123', 'choice_and_categories'),
  ('20261127075639', 'pilot_tickets_nov')
on conflict (version) do nothing;

notify pgrst, 'reload schema';
