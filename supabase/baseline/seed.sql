-- =====================================================================
-- seed.sql: the starting rows every new club database needs.
--
-- Run ONCE on a new club database, right after baseline.sql.
-- Safe to run twice: every insert skips rows that already exist.
--
-- What it adds:
--   1. The permission catalog (32 keys). The portal and the database both
--      check these keys; a club can't invent new ones.
--   2. The four default roles (Admin, Manager, Inspector, Cleaner) with the
--      permissions they have at O House today (copied from the live database
--      on 22 Nov 2026). The club's admin can change them later on the portal's
--      Roles screen, except Admin, which is locked.
--   3. Which roles a Manager may give to new staff (Inspector, Cleaner).
--   4. The force-update row for the app (min_build 0 = nobody is forced).
--
-- What it does NOT add (club-specific, see club-setup.sql and the runbook):
--   departments, places, staff, the first Admin, the gateway-key hashes,
--   the club zone, About/Policies text, report-mail settings.
--
-- Editing: change a default here only for clubs created AFTER the change.
-- To change something in clubs that already exist, write a new migration in
-- supabase/migrations instead.
-- =====================================================================

begin;

-- 1. Permission catalog ------------------------------------------------
insert into public.permissions (key, section, module, action, label_en, label_ar, sort) values
  ('portal.view',              'access',     'portal',        'view',         'Sign in to the admin portal',                          'الدخول إلى لوحة الإدارة',                   10),
  ('staff_app.view',           'access',     'staff_app',     'view',         'Use the staff app and be assigned checklists',          'استخدام تطبيق الموظفين وتلقي المهام',         20),
  ('checklists.view',          'checklists', 'checklists',    'view',         'See checklists',                                        'عرض المهام',                                30),
  ('checklists.create',        'checklists', 'checklists',    'create',       'Create and assign checklists',                          'إنشاء المهام وإسنادها',                      40),
  ('checklists.edit',          'checklists', 'checklists',    'edit',         'Extend deadlines and move checklists on the tracker',   'تمديد موعد المهام ونقلها في متابعة المهام',   50),
  ('checklists.delete',        'checklists', 'checklists',    'delete',       'Delete checklists',                                     'حذف المهام',                                60),
  ('review.edit',              'checklists', 'review',        'edit',         'Approve checklists or send them back',                  'اعتماد المهام أو إعادتها',                   70),
  ('assignments.unlock_place', 'checklists', 'assignments',   'unlock_place', 'Unlock a place without scanning its QR',                'فتح مكان دون مسح رمز QR',                   75),
  ('planner.view',             'checklists', 'planner',       'view',         'See the rounds planner',                                'عرض مخطط الجولات',                          80),
  ('planner.create',           'checklists', 'planner',       'create',       'Schedule rounds and add round templates',               'جدولة الجولات وإضافة قوالبها',               90),
  ('planner.edit',             'checklists', 'planner',       'edit',         'Edit round templates',                                  'تعديل قوالب الجولات',                       100),
  ('planner.delete',           'checklists', 'planner',       'delete',       'Delete round templates',                                'حذف قوالب الجولات',                         110),
  ('reports.view',             'checklists', 'reports',       'view',         'See reports',                                           'عرض التقارير',                              120),
  ('places.view',              'places',     'places',        'view',         'See places and templates',                              'عرض الأماكن والقوالب',                      130),
  ('places.create',            'places',     'places',        'create',       'Add places and templates',                              'إضافة الأماكن والقوالب',                    140),
  ('places.edit',              'places',     'places',        'edit',         'Edit places and templates',                             'تعديل الأماكن والقوالب',                    150),
  ('places.delete',            'places',     'places',        'delete',       'Delete places and templates',                           'حذف الأماكن والقوالب',                      160),
  ('departments.view',         'places',     'departments',   'view',         'See departments',                                       'عرض الأقسام',                               170),
  ('departments.create',       'places',     'departments',   'create',       'Add departments',                                       'إضافة الأقسام',                             180),
  ('departments.edit',         'places',     'departments',   'edit',         'Rename departments',                                    'تعديل الأقسام',                             190),
  ('departments.delete',       'places',     'departments',   'delete',       'Delete departments',                                    'حذف الأقسام',                               200),
  ('users.view',               'staff',      'users',         'view',         'See the staff list',                                    'عرض قائمة المستخدمين',                      210),
  ('users.create',             'staff',      'users',         'create',       'Add staff accounts',                                    'إضافة حسابات الموظفين',                     220),
  ('users.edit',               'staff',      'users',         'edit',         'Change a person''s department, manager, role and password', 'تغيير قسم الموظف ومديره ودوره وكلمة المرور', 230),
  ('users.delete',             'staff',      'users',         'delete',       'Delete users (built-in Admin only)',                    'حذف المستخدمين (للمسؤول الأساسي فقط)',      240),
  ('phones.view',              'staff',      'phones',        'view',         'See phone numbers',                                     'عرض أرقام الهواتف',                         240),
  ('roles.view',               'staff',      'roles',         'view',         'See roles and their history',                           'عرض الأدوار وسجل تغييراتها',                250),
  ('roles.create',             'staff',      'roles',         'create',       'Create roles',                                          'إنشاء الأدوار',                             260),
  ('roles.edit',               'staff',      'roles',         'edit',         'Edit roles',                                            'تعديل الأدوار',                             270),
  ('roles.delete',             'staff',      'roles',         'delete',       'Delete roles',                                          'حذف الأدوار',                               280),
  ('club_settings.view',       'club',       'club_settings', 'view',         'See club settings',                                     'عرض إعدادات النادي',                        290),
  ('club_settings.edit',       'club',       'club_settings', 'edit',         'Edit the About and Policies text',                      'تعديل نص «عن التطبيق» و«السياسات»',          300)
on conflict (key) do nothing;

-- 2. Default roles -----------------------------------------------------
-- scope: own = only their own checklists; team = the people who report to
-- them; departments = chosen departments; all = the whole club.
insert into public.roles (key, name_en, name_ar, scope, locked) values
  ('admin',     'Admin',     'مدير',       'all',  true),
  ('manager',   'Manager',   'مشرف',       'team', false),
  ('inspector', 'Inspector', 'مفتش',       'own',  false),
  ('cleaner',   'Cleaner',   'عامل نظافة', 'own',  false)
on conflict (key) do nothing;

-- What each default role may do. Admin gets everything except
-- staff_app.view (admins don't receive checklists on the phone).
insert into public.role_permissions (role_id, permission_key)
select r.id, p.key
from public.roles r
join (values
  ('admin', 'portal.view'), ('admin', 'checklists.view'), ('admin', 'checklists.create'),
  ('admin', 'checklists.edit'), ('admin', 'checklists.delete'), ('admin', 'review.edit'),
  ('admin', 'assignments.unlock_place'), ('admin', 'planner.view'), ('admin', 'planner.create'),
  ('admin', 'planner.edit'), ('admin', 'planner.delete'), ('admin', 'reports.view'),
  ('admin', 'places.view'), ('admin', 'places.create'), ('admin', 'places.edit'),
  ('admin', 'places.delete'), ('admin', 'departments.view'), ('admin', 'departments.create'),
  ('admin', 'departments.edit'), ('admin', 'departments.delete'), ('admin', 'users.view'),
  ('admin', 'users.create'), ('admin', 'users.edit'), ('admin', 'users.delete'), ('admin', 'phones.view'),
  ('admin', 'roles.view'), ('admin', 'roles.create'), ('admin', 'roles.edit'),
  ('admin', 'roles.delete'), ('admin', 'club_settings.view'), ('admin', 'club_settings.edit'),

  ('manager', 'portal.view'), ('manager', 'checklists.view'), ('manager', 'checklists.create'),
  ('manager', 'checklists.edit'), ('manager', 'review.edit'), ('manager', 'planner.view'),
  ('manager', 'planner.create'), ('manager', 'planner.edit'), ('manager', 'planner.delete'),
  ('manager', 'reports.view'), ('manager', 'places.view'), ('manager', 'places.create'),
  ('manager', 'places.edit'), ('manager', 'places.delete'), ('manager', 'departments.view'),
  ('manager', 'departments.create'), ('manager', 'departments.edit'), ('manager', 'departments.delete'),
  ('manager', 'users.view'), ('manager', 'users.edit'),

  ('inspector', 'portal.view'), ('inspector', 'staff_app.view'), ('inspector', 'checklists.view'),
  ('inspector', 'checklists.create'), ('inspector', 'checklists.edit'), ('inspector', 'review.edit'),
  ('inspector', 'planner.view'), ('inspector', 'places.view'), ('inspector', 'departments.view'),

  ('cleaner', 'staff_app.view')
) as want(role_key, perm) on want.role_key = r.key
join public.permissions p on p.key = want.perm
on conflict do nothing;

-- 3. A Manager may give new staff these roles ---------------------------
insert into public.role_assignable (role_id, assignable_role_id)
select m.id, a.id
from public.roles m
join public.roles a on a.key in ('inspector', 'cleaner')
where m.key = 'manager'
on conflict do nothing;

-- 4. App force-update row (one row only; raise min_build to force an update)
insert into public.app_release (id, min_build, update_url)
values (true, 0, null)
on conflict (id) do nothing;

commit;
