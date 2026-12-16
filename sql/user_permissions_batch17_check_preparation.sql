-- ============================================================================
-- USER & PERMISSIONS — BATCH 17: تسجيل "إعداد الشيكات" + جداولها + مسار الموافقات
-- ============================================================================
-- هذا الملف SQL جاهز للتشغيل اليدوي على Supabase SQL Editor فقط (مرة واحدة،
-- وآمن لإعادة التشغيل). لم يُشغَّل من قبل Claude — لا يوجد اتصال مباشر بقاعدة
-- البيانات بهذه الجلسة.
--
-- شاشة جديدة كلياً: أمين الصندوق يعبّي طلب شيك (الاسم، البيان، المبلغ، المعززات
-- — كلها إجبارية) ثم يُرسل للموافقة على أحد مسارين يحدده مدير الشاشة:
--   fm_then_auditor : أمين الصندوق ← المدير المالي ← المدقق   (الافتراضي)
--   auditor_direct  : أمين الصندوق ← المدقق مباشرة
--
-- مبدأ الأمان: لا يوجد أي سياسة كتابة مباشرة على الجداول. كل إنشاء/موافقة/رفض
-- يمر عبر دوال SECURITY DEFINER تتحقق من الدور والحالة والحقول الإجبارية ووجود
-- المرفقات فعلياً بالتخزين — فلا يمكن تجاوز المسار حتى من خارج الشاشة.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 1) تسجيل الشاشة بجدول screens — تظهر كعمود جديد بمصفوفة الصلاحيات
-- ----------------------------------------------------------------------------
insert into public.screens (id, name, file, status, screen_type) values
  ('check-preparation', 'إعداد الشيكات', 'شاشة_إعداد_الشيكات.html', 'active', 'business')
on conflict (id) do nothing;


-- ----------------------------------------------------------------------------
-- 2) الجداول
-- ----------------------------------------------------------------------------
-- إعداد مسار الموافقة (صف واحد)
create table if not exists public.chk_settings(
  id            smallint primary key default 1 check (id = 1),
  workflow_mode text not null default 'fm_then_auditor'
                check (workflow_mode in ('fm_then_auditor','auditor_direct')),
  updated_by    uuid references auth.users(id),
  updated_at    timestamptz not null default now()
);
insert into public.chk_settings (id) values (1) on conflict (id) do nothing;

-- أدوار المستخدمين داخل الشاشة (أمين صندوق / مدير مالي / مدقق)
create table if not exists public.chk_user_roles(
  user_id     uuid not null references auth.users(id) on delete cascade,
  role        text not null check (role in ('cashier','finance_manager','auditor')),
  assigned_by uuid references auth.users(id),
  assigned_at timestamptz not null default now(),
  primary key (user_id, role)
);

-- طلبات الشيكات
create table if not exists public.chk_requests(
  id              uuid primary key,
  req_no          bigint generated always as identity unique,
  payee_name      text not null check (length(btrim(payee_name)) > 0),
  description     text not null check (length(btrim(description)) > 0),
  amount          numeric(14,3) not null check (amount > 0),
  attachments     jsonb not null check (jsonb_typeof(attachments) = 'array' and jsonb_array_length(attachments) > 0),
  workflow_mode   text not null check (workflow_mode in ('fm_then_auditor','auditor_direct')),
  status          text not null check (status in ('pending_fm','pending_auditor','approved','rejected')),
  rejected_stage  text check (rejected_stage in ('finance_manager','auditor')),
  created_by      uuid not null references auth.users(id),
  created_by_name text,
  created_at      timestamptz not null default now(),
  fm_by           uuid references auth.users(id),
  fm_by_name      text,
  fm_at           timestamptz,
  fm_note         text,
  auditor_by      uuid references auth.users(id),
  auditor_by_name text,
  auditor_at      timestamptz,
  auditor_note    text
);
create index if not exists idx_chk_requests_status  on public.chk_requests(status);
create index if not exists idx_chk_requests_creator on public.chk_requests(created_by);

-- سجل الحركات (أثر تدقيقي غير قابل للتعديل من الواجهة)
create table if not exists public.chk_request_log(
  id          bigint generated always as identity primary key,
  request_id  uuid not null references public.chk_requests(id) on delete cascade,
  action      text not null,          -- submit / approve / reject
  from_status text,
  to_status   text not null,
  note        text,
  actor       uuid references auth.users(id),
  actor_name  text,
  at          timestamptz not null default now()
);
create index if not exists idx_chk_log_request on public.chk_request_log(request_id);


-- ----------------------------------------------------------------------------
-- 3) دوال مساعدة (SECURITY DEFINER لتجنب Recursive RLS)
-- ----------------------------------------------------------------------------
-- مدير الشاشة: مدير صلاحيات عام، أو ADMIN على شاشة إعداد الشيكات
create or replace function public.chk_is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_permissions_admin()
      or exists (select 1 from public.user_screen_permissions u
                 where u.user_id = auth.uid() and u.screen_id = 'check-preparation'
                   and u.permission = 'ADMIN');
$$;

-- الدور فعّال فقط إذا المستخدم عنده أيضاً صلاحية INPUT/ADMIN على الشاشة
-- (سحب صلاحية الشاشة من المصفوفة يوقف الدور فوراً)
create or replace function public.chk_has_role(p_role text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.chk_user_roles r
                 where r.user_id = auth.uid() and r.role = p_role)
     and exists (select 1 from public.user_screen_permissions u
                 where u.user_id = auth.uid() and u.screen_id = 'check-preparation'
                   and u.permission in ('INPUT','ADMIN'));
$$;

create or replace function public.chk_actor_name()
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select coalesce(nullif(btrim(p.full_name), ''), p.email) from public.profiles p where p.id = auth.uid()),
    auth.jwt() ->> 'email');
$$;


-- ----------------------------------------------------------------------------
-- 4) RLS — قراءة فقط؛ لا سياسات insert/update/delete إطلاقاً (الكتابة عبر الدوال)
-- ----------------------------------------------------------------------------
alter table public.chk_settings    enable row level security;
alter table public.chk_user_roles  enable row level security;
alter table public.chk_requests    enable row level security;
alter table public.chk_request_log enable row level security;

drop policy if exists chk_settings_select on public.chk_settings;
create policy chk_settings_select on public.chk_settings
  for select using (
    public.chk_is_admin()
    or exists (select 1 from public.user_screen_permissions u
               where u.user_id = auth.uid() and u.screen_id = 'check-preparation')
  );

drop policy if exists chk_user_roles_select on public.chk_user_roles;
create policy chk_user_roles_select on public.chk_user_roles
  for select using (user_id = auth.uid() or public.chk_is_admin());

-- أمين الصندوق يرى طلباته فقط؛ المدير المالي والمدقق ومدير الشاشة يرون الكل
drop policy if exists chk_requests_select on public.chk_requests;
create policy chk_requests_select on public.chk_requests
  for select using (
    public.chk_is_admin()
    or public.chk_has_role('finance_manager')
    or public.chk_has_role('auditor')
    or (created_by = auth.uid()
        and exists (select 1 from public.user_screen_permissions u
                    where u.user_id = auth.uid() and u.screen_id = 'check-preparation'))
  );

drop policy if exists chk_request_log_select on public.chk_request_log;
create policy chk_request_log_select on public.chk_request_log
  for select using (
    exists (select 1 from public.chk_requests q where q.id = request_id)  -- يخضع لـ RLS الطلبات
  );


-- ----------------------------------------------------------------------------
-- 5) دوال العمليات
-- ----------------------------------------------------------------------------
-- 5-أ) إرسال طلب شيك (أمين الصندوق). p_attachments = مصفوفة JSON:
--      [{"path":"<uid>/<request_id>/<file>","name":"الاسم الأصلي","size":123,"type":"application/pdf"}, ...]
create or replace function public.chk_submit(
  p_id uuid, p_payee_name text, p_description text, p_amount numeric, p_attachments jsonb)
returns public.chk_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid    uuid := auth.uid();
  v_mode   text;
  v_status text;
  v_prefix text;
  v_count  int;
  v_found  int;
  r        public.chk_requests;
begin
  if v_uid is null then raise exception 'غير مسجّل الدخول'; end if;
  if not public.chk_has_role('cashier') then
    raise exception 'إنشاء طلب الشيك مقصور على أمين الصندوق';
  end if;
  if p_id is null then raise exception 'معرّف الطلب مفقود'; end if;
  if nullif(btrim(coalesce(p_payee_name, '')), '') is null then raise exception 'الاسم إجباري'; end if;
  if nullif(btrim(coalesce(p_description, '')), '') is null then raise exception 'البيان إجباري'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'مبلغ الشيك إجباري ويجب أن يكون أكبر من صفر'; end if;
  if p_attachments is null or jsonb_typeof(p_attachments) <> 'array' or jsonb_array_length(p_attachments) = 0 then
    raise exception 'إرفاق المعززات إجباري — لا يمكن إرسال الطلب بدون مرفق واحد على الأقل';
  end if;

  -- كل مرفق يجب أن يكون داخل مجلد هذا المستخدم/هذا الطلب، وموجوداً فعلياً بالتخزين
  v_prefix := v_uid::text || '/' || p_id::text || '/';
  v_count  := jsonb_array_length(p_attachments);
  if exists (select 1 from jsonb_array_elements(p_attachments) e
             where coalesce(e ->> 'path', '') not like v_prefix || '%') then
    raise exception 'مسار مرفق غير صالح';
  end if;
  select count(distinct o.name) into v_found
  from storage.objects o
  where o.bucket_id = 'check-attachments'
    and o.name in (select e ->> 'path' from jsonb_array_elements(p_attachments) e);
  if v_found <> v_count then
    raise exception 'لم يكتمل رفع المعززات — أعد المحاولة';
  end if;

  select workflow_mode into v_mode from public.chk_settings where id = 1;
  v_mode   := coalesce(v_mode, 'fm_then_auditor');
  v_status := case when v_mode = 'auditor_direct' then 'pending_auditor' else 'pending_fm' end;

  insert into public.chk_requests
    (id, payee_name, description, amount, attachments, workflow_mode, status, created_by, created_by_name)
  values
    (p_id, btrim(p_payee_name), btrim(p_description), round(p_amount, 3), p_attachments,
     v_mode, v_status, v_uid, public.chk_actor_name())
  returning * into r;

  insert into public.chk_request_log (request_id, action, from_status, to_status, actor, actor_name)
  values (r.id, 'submit', null, r.status, v_uid, r.created_by_name);
  return r;
end $$;

-- 5-ب) موافقة / رفض (المدير المالي أو المدقق حسب حالة الطلب)
create or replace function public.chk_decide(p_id uuid, p_action text, p_note text default null)
returns public.chk_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid  uuid := auth.uid();
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_name text;
  v_from text;
  r      public.chk_requests;
begin
  if v_uid is null then raise exception 'غير مسجّل الدخول'; end if;
  if p_action is null or p_action not in ('approve','reject') then raise exception 'إجراء غير معروف'; end if;
  if p_action = 'reject' and v_note is null then raise exception 'سبب الرفض إجباري'; end if;

  select * into r from public.chk_requests where id = p_id for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  if r.created_by = v_uid then
    raise exception 'فصل المهام: لا يجوز لمُعِدّ الطلب الموافقة على طلبه أو رفضه';
  end if;

  v_name := public.chk_actor_name();
  v_from := r.status;

  if r.status = 'pending_fm' then
    if not public.chk_has_role('finance_manager') then
      raise exception 'هذا الطلب بانتظار المدير المالي — لا تملك هذا الدور';
    end if;
    update public.chk_requests set
      fm_by = v_uid, fm_by_name = v_name, fm_at = now(), fm_note = v_note,
      status = case when p_action = 'approve' then 'pending_auditor' else 'rejected' end,
      rejected_stage = case when p_action = 'reject' then 'finance_manager' end
    where id = p_id returning * into r;

  elsif r.status = 'pending_auditor' then
    if not public.chk_has_role('auditor') then
      raise exception 'هذا الطلب بانتظار المدقق — لا تملك هذا الدور';
    end if;
    if r.fm_by = v_uid then
      raise exception 'فصل المهام: لا يجوز لنفس الشخص الموافقة كمدير مالي وكمدقق على نفس الطلب';
    end if;
    update public.chk_requests set
      auditor_by = v_uid, auditor_by_name = v_name, auditor_at = now(), auditor_note = v_note,
      status = case when p_action = 'approve' then 'approved' else 'rejected' end,
      rejected_stage = case when p_action = 'reject' then 'auditor' end
    where id = p_id returning * into r;

  else
    raise exception 'الطلب مُغلق (معتمد أو مرفوض) ولا يقبل إجراءً جديداً';
  end if;

  insert into public.chk_request_log (request_id, action, from_status, to_status, note, actor, actor_name)
  values (r.id, p_action, v_from, r.status, v_note, v_uid, v_name);
  return r;
end $$;

-- 5-ج) تغيير مسار الموافقة (مدير الشاشة فقط) — يسري على الطلبات الجديدة فقط
create or replace function public.chk_set_mode(p_mode text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.chk_is_admin() then raise exception 'تغيير مسار الموافقة مقصور على مدير الشاشة'; end if;
  if p_mode is null or p_mode not in ('fm_then_auditor','auditor_direct') then raise exception 'مسار غير معروف'; end if;
  update public.chk_settings set workflow_mode = p_mode, updated_by = auth.uid(), updated_at = now() where id = 1;
end $$;

-- 5-د) إسناد/سحب دور لمستخدم (مدير الشاشة فقط)
create or replace function public.chk_set_role(p_user uuid, p_role text, p_enabled boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.chk_is_admin() then raise exception 'إدارة الأدوار مقصورة على مدير الشاشة'; end if;
  if p_role is null or p_role not in ('cashier','finance_manager','auditor') then raise exception 'دور غير معروف'; end if;
  if p_enabled then
    insert into public.chk_user_roles (user_id, role, assigned_by) values (p_user, p_role, auth.uid())
    on conflict (user_id, role) do nothing;
  else
    delete from public.chk_user_roles where user_id = p_user and role = p_role;
  end if;
end $$;

-- 5-هـ) قائمة مستخدمي الشاشة مع أدوارهم (مدير الشاشة فقط) — لتبويب الإعدادات
create or replace function public.chk_list_users()
returns table (user_id uuid, email text, full_name text, permission text, roles text[])
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.chk_is_admin() then raise exception 'مقصور على مدير الشاشة'; end if;
  return query
    select u.user_id, p.email::text, p.full_name::text, u.permission::text,
           coalesce((select array_agg(r.role order by r.role) from public.chk_user_roles r
                     where r.user_id = u.user_id), '{}'::text[])
    from public.user_screen_permissions u
    left join public.profiles p on p.id = u.user_id
    where u.screen_id = 'check-preparation'
    order by p.full_name nulls last, p.email;
end $$;

revoke all on function public.chk_submit(uuid, text, text, numeric, jsonb) from public, anon;
revoke all on function public.chk_decide(uuid, text, text)               from public, anon;
revoke all on function public.chk_set_mode(text)                         from public, anon;
revoke all on function public.chk_set_role(uuid, text, boolean)          from public, anon;
revoke all on function public.chk_list_users()                           from public, anon;
grant execute on function public.chk_submit(uuid, text, text, numeric, jsonb) to authenticated;
grant execute on function public.chk_decide(uuid, text, text)               to authenticated;
grant execute on function public.chk_set_mode(text)                         to authenticated;
grant execute on function public.chk_set_role(uuid, text, boolean)          to authenticated;
grant execute on function public.chk_list_users()                           to authenticated;


-- ----------------------------------------------------------------------------
-- 6) تخزين المعززات — Bucket خاص (غير عام)، 10MB للملف، بلا تعديل/حذف من الواجهة
--    مسار الملف: <user_id>/<request_id>/<file>
-- ----------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit)
values ('check-attachments', 'check-attachments', false, 10485760)
on conflict (id) do nothing;

drop policy if exists chk_att_insert on storage.objects;
create policy chk_att_insert on storage.objects
  for insert to authenticated with check (
    bucket_id = 'check-attachments'
    and (storage.foldername(name))[1] = auth.uid()::text
    and public.chk_has_role('cashier')
  );

drop policy if exists chk_att_select on storage.objects;
create policy chk_att_select on storage.objects
  for select to authenticated using (
    bucket_id = 'check-attachments'
    and ( (storage.foldername(name))[1] = auth.uid()::text
          or public.chk_is_admin()
          or public.chk_has_role('finance_manager')
          or public.chk_has_role('auditor') )
  );


-- ============================================================================
-- ⚠️ خطوات إلزامية بعد تشغيل هذا الملف:
-- ============================================================================
-- 1) من شاشة "إدارة المستخدمين والصلاحيات": امنح عمود "إعداد الشيكات":
--      • ADMIN  لمن يدير الإعدادات (مسار الموافقة + إسناد الأدوار).
--      • INPUT  لأمين الصندوق والمدير المالي والمدقق.
--    (VIEW لا يكفي لأي إجراء — الدور لا يعمل إلا مع INPUT أو ADMIN.)
-- 2) من داخل شاشة إعداد الشيكات ← تبويب "الإعدادات" (يظهر لـ ADMIN فقط):
--      • اختر مسار الموافقة.
--      • أسند لكل مستخدم دوره: أمين صندوق / مدير مالي / مدقق.
-- ============================================================================
