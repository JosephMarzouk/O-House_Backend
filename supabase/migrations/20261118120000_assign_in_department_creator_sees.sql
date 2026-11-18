-- =====================================================================
-- A creator always sees what he created; a manager assigns only his own
-- department
--
-- Club ticket: a team-scope manager created a checklist, assigned it to a
-- person from another department who does not report to him, and then got
-- "Page not found" on it. Two rules disagreed:
--   * who may be assigned: check_assignees checked nothing for scope team
--     (the portal even offered every active staff member);
--   * who may read: for scope team, can_see_submission wants an inspector or
--     assignee who reports to the caller. created_by was never considered.
--
-- 1. check_assignees: a caller whose role scope is team or own may assign
--    only himself and people in his own department (profiles.department_id
--    equal to his, whoever their manager is). A caller with no department
--    may assign only himself. Scope all and scope departments are as before.
--    No caller (service role, cron: my_role() is null) is as before too.
-- 2. submissions_select: created_by = the caller is one more way in. The
--    child tables (assignment_items, submission_events, place_scans,
--    task_groups) already follow submissions through an exists subquery, and
--    evidence is signed by the API only for paths read as the user, so they
--    follow. can_see_submission / require_in_scope are untouched: they guard
--    the write functions (approve, reject, extend, unlock), and a creator
--    does not gain those.
-- =====================================================================

create or replace function private.check_assignees(p_ids uuid[])
returns void language plpgsql stable security definer set search_path = '' as $$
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

revoke all on function private.check_assignees(uuid[]) from public;

drop policy submissions_select on public.submissions;
create policy submissions_select on public.submissions for select to authenticated using (
  inspector_id = (select auth.uid())
  or (select auth.uid()) = any (assignee_ids)
  or created_by = (select auth.uid())
  or ((select public.has_permission('checklists.view'))
      and ((select (private.my_role()).scope) = 'all'
           or private.can_see_submission(inspector_id, assignee_ids, template_id, source_template_id))));
