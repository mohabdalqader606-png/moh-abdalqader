-- ============================================================================
-- USER & PERMISSIONS — BATCH 17: محترف اللحوم – تسوية الفواتير المسددة
-- (screen_id = 'meat-guest-sales')  —  يُشغَّل بعد batch 8 و batch 16
-- ============================================================================
-- هذا الملف SQL للتشغيل اليدوي على Supabase SQL Editor فقط (مشروع KFC).
-- لم يُشغَّل من قبل Claude على قاعدة البيانات الفعلية — اختُبر على نسخة Postgres محلية.
-- آمن لإعادة التشغيل (add column if not exists / create or replace).
--
-- الغرض: فواتير مسددة فعلياً (مثلاً قبل إضافة خانة «رقم الفاتورة المسددة») تُعلَّم «مسوّاة»
-- فتختفي من قائمة الفواتير غير المسددة في سند القبض.
--   - التسوية لا تغيّر أي مبلغ ولا رصيد ولا تؤثر على الاعتمادات — هي علامة متابعة فقط.
--   - بيان التسوية إلزامي، ويُحفظ المنفذ والوقت، وتُسجَّل في سجل التدقيق (INV_SETTLE / INV_UNSETTLE).
--   - تتم فقط عبر الدالتين mp_gs_inv_settle / mp_gs_inv_unsettle (صلاحية INPUT فأعلى).
--   - يمكن إلغاء التسوية مع ذكر السبب.
-- الشاشة تعمل قبل تشغيله (يُخفى زر التسوية) وبعده.
-- ============================================================================

alter table public.mp_gs_transactions add column if not exists settled_at timestamptz;
alter table public.mp_gs_transactions add column if not exists settled_by uuid;
alter table public.mp_gs_transactions add column if not exists settled_by_name text;
alter table public.mp_gs_transactions add column if not exists settle_reason text;

-- ---- trigger الحركات (نفس batch 16 + التسوية) ----
create or replace function public.mp_gs_tx_before()
returns trigger language plpgsql security definer set search_path = public as $$
declare biz_changed boolean;
begin
  if tg_op = 'DELETE' then
    raise exception 'الحذف النهائي للحركات غير مسموح. استخدم الإلغاء مع ذكر السبب.';
  end if;
  new.paid_inv := case when new.type = 'pay' then btrim(coalesce(new.paid_inv, '')) else '' end;
  if public.mp_gs_importing() then return new; end if;

  if tg_op = 'INSERT' then
    new.created_at := now(); new.created_by := auth.uid(); new.created_by_name := public.mp_gs_actor_name();
    new.rev := 0; new.migrated := false;
    new.modified_at := null; new.modified_by := null; new.modified_by_name := null; new.modified_reason := null;
    new.voided_at := null; new.voided_by := null; new.voided_by_name := null; new.void_reason := null;
    new.settled_at := null; new.settled_by := null; new.settled_by_name := null; new.settle_reason := null;
    return new;
  end if;

  -- UPDATE
  if new.id <> old.id or new.created_at is distinct from old.created_at or new.created_by is distinct from old.created_by
     or new.created_by_name is distinct from old.created_by_name or new.migrated <> old.migrated then
    raise exception 'لا يمكن تعديل بيانات الإنشاء للحركة';
  end if;
  if new.rev <> old.rev + 1 then
    raise exception 'تعارض: الحركة عُدّلت من مستخدم آخر (rev %). أعد تحميل البيانات.', old.rev using errcode = 'PT409';
  end if;

  if old.voided_at is null and new.voided_at is not null then            -- إلغاء
    if coalesce(btrim(new.void_reason), '') = '' then raise exception 'سبب الإلغاء إلزامي'; end if;
    new.voided_at := now(); new.voided_by := auth.uid(); new.voided_by_name := public.mp_gs_actor_name();
    new.type := old.type; new.doc_date := old.doc_date; new.doc_no := old.doc_no; new.cust := old.cust;
    new.amount := old.amount; new.note := old.note; new.cust_status := old.cust_status; new.paid_inv := old.paid_inv;
    new.settled_at := old.settled_at; new.settled_by := old.settled_by; new.settled_by_name := old.settled_by_name; new.settle_reason := old.settle_reason;
    new.modified_at := old.modified_at; new.modified_by := old.modified_by; new.modified_by_name := old.modified_by_name; new.modified_reason := old.modified_reason;
    return new;
  end if;
  if old.voided_at is not null and new.voided_at is null then            -- استعادة
    if coalesce(btrim(new.modified_reason), '') = '' or new.modified_reason is not distinct from old.modified_reason then
      raise exception 'سبب الاستعادة إلزامي';
    end if;
    new.voided_by := null; new.voided_by_name := null; new.void_reason := null;
    new.modified_at := now(); new.modified_by := auth.uid(); new.modified_by_name := public.mp_gs_actor_name();
    return new;
  end if;
  if old.voided_at is not null then
    raise exception 'لا يمكن تعديل حركة ملغاة. استعدها أولاً.';
  end if;
  if new.voided_by is distinct from old.voided_by or new.void_reason is distinct from old.void_reason then
    raise exception 'بيانات الإلغاء لا تُعدّل مباشرة';
  end if;

  biz_changed := (new.type, new.doc_date, new.doc_no, new.cust, new.amount, new.note, new.cust_status, new.paid_inv)
                 is distinct from (old.type, old.doc_date, old.doc_no, old.cust, old.amount, old.note, old.cust_status, old.paid_inv);
  -- تسوية فاتورة (من mp_gs_inv_settle / mp_gs_inv_unsettle فقط): لا تغيّر أي حقل مالي ولا ختم التعديل
  if (new.settled_at, new.settled_by, new.settled_by_name, new.settle_reason)
     is distinct from (old.settled_at, old.settled_by, old.settled_by_name, old.settle_reason) then
    if coalesce(current_setting('mp_gs.settle', true), '') <> 'on' then raise exception 'التسوية تتم من زر التسوية فقط'; end if;
    if biz_changed or new.dup_ack is distinct from old.dup_ack then raise exception 'لا يمكن تعديل بيانات الفاتورة مع التسوية'; end if;
    if new.type not in ('inv','blk') then raise exception 'التسوية للفواتير فقط'; end if;
    if new.settled_at is not null then
      if coalesce(btrim(new.settle_reason), '') = '' then raise exception 'بيان التسوية إلزامي'; end if;
      new.settled_at := now(); new.settled_by := auth.uid(); new.settled_by_name := public.mp_gs_actor_name();
    else
      new.settled_by := null; new.settled_by_name := null; new.settle_reason := null;
    end if;
    new.modified_at := old.modified_at; new.modified_by := old.modified_by; new.modified_by_name := old.modified_by_name; new.modified_reason := old.modified_reason;
    return new;
  end if;
  if new.type not in ('inv','blk') then
    new.settled_at := null; new.settled_by := null; new.settled_by_name := null; new.settle_reason := null;
  end if;
  if biz_changed or new.dup_ack is distinct from old.dup_ack then
    if coalesce(btrim(new.modified_reason), '') = '' then raise exception 'سبب التعديل إلزامي'; end if;
  end if;
  new.modified_at := now(); new.modified_by := auth.uid(); new.modified_by_name := public.mp_gs_actor_name();
  return new;
end $$;

-- ---- ما بعد الحركات (نفس batch 8 + تدقيق التسوية بدون تعليم الاعتمادات) ----
create or replace function public.mp_gs_tx_after()
returns trigger language plpgsql security definer set search_path = public as $$
declare act text; rsn text;
begin
  if public.mp_gs_importing() then return null; end if;
  if tg_op = 'INSERT' then
    perform public.mp_gs_audit('TX_ADD', 'transaction', new.id, null, to_jsonb(new), null, null);
    perform public.mp_gs_mark_stale(new.doc_date, 'أُضيفت حركة ' || new.doc_no || ' بتاريخ ' || new.doc_date);
    return null;
  end if;
  if old.voided_at is null and new.voided_at is not null then act := 'TX_VOID'; rsn := new.void_reason;
  elsif old.voided_at is not null and new.voided_at is null then act := 'TX_RESTORE'; rsn := new.modified_reason;
  elsif (old.settled_at is null) <> (new.settled_at is null) then
    -- التسوية لا تغيّر أي رصيد → لا تُعلَّم الاعتمادات كبحاجة لإعادة اعتماد
    perform public.mp_gs_audit(case when new.settled_at is not null then 'INV_SETTLE' else 'INV_UNSETTLE' end, 'transaction', new.id,
      to_jsonb(old), to_jsonb(new), coalesce(new.settle_reason, nullif(current_setting('mp_gs.settle_reason', true), '')), null);
    return null;
  else act := 'TX_EDIT'; rsn := new.modified_reason; end if;
  perform public.mp_gs_audit(act, 'transaction', new.id, to_jsonb(old), to_jsonb(new), rsn, null);
  perform public.mp_gs_mark_stale(least(old.doc_date, new.doc_date), act || ' للمستند ' || new.doc_no);
  return null;
end $$;

-- ---- تسوية فاتورة / إلغاء التسوية ----
create or replace function public.mp_gs_inv_settle(p_id text, p_rev int, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t public.mp_gs_transactions;
begin
  if not public.mp_gs_can('INPUT') then raise exception 'صلاحيتك لا تسمح بتسوية الفواتير'; end if;
  if coalesce(btrim(p_reason),'') = '' then raise exception 'بيان التسوية إلزامي'; end if;
  select * into t from public.mp_gs_transactions where id = p_id for update;
  if t.id is null then raise exception 'الفاتورة غير موجودة'; end if;
  if t.rev <> p_rev then raise exception 'تعارض: الفاتورة عُدّلت من مستخدم آخر. أعد تحميل البيانات.' using errcode = 'PT409'; end if;
  if t.voided_at is not null then raise exception 'لا يمكن تسوية فاتورة ملغاة'; end if;
  if t.type not in ('inv','blk') then raise exception 'التسوية للفواتير فقط'; end if;
  if t.settled_at is not null then raise exception 'الفاتورة مسوّاة مسبقاً'; end if;
  perform set_config('mp_gs.settle', 'on', true);
  update public.mp_gs_transactions set settled_at = now(), settle_reason = btrim(p_reason), rev = rev + 1 where id = p_id returning * into t;
  perform set_config('mp_gs.settle', '', true);
  return to_jsonb(t);
end $$;

create or replace function public.mp_gs_inv_unsettle(p_id text, p_rev int, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t public.mp_gs_transactions;
begin
  if not public.mp_gs_can('INPUT') then raise exception 'صلاحيتك لا تسمح بإلغاء التسوية'; end if;
  if coalesce(btrim(p_reason),'') = '' then raise exception 'سبب إلغاء التسوية إلزامي'; end if;
  select * into t from public.mp_gs_transactions where id = p_id for update;
  if t.id is null then raise exception 'الفاتورة غير موجودة'; end if;
  if t.rev <> p_rev then raise exception 'تعارض: الفاتورة عُدّلت من مستخدم آخر. أعد تحميل البيانات.' using errcode = 'PT409'; end if;
  if t.settled_at is null then raise exception 'الفاتورة غير مسوّاة'; end if;
  perform set_config('mp_gs.settle', 'on', true);
  perform set_config('mp_gs.settle_reason', btrim(p_reason), true);
  update public.mp_gs_transactions set settled_at = null, rev = rev + 1 where id = p_id returning * into t;
  perform set_config('mp_gs.settle', '', true);
  perform set_config('mp_gs.settle_reason', '', true);
  return to_jsonb(t);
end $$;

revoke execute on function public.mp_gs_inv_settle(text,int,text), public.mp_gs_inv_unsettle(text,int,text) from public, anon;
grant execute on function public.mp_gs_inv_settle(text,int,text), public.mp_gs_inv_unsettle(text,int,text) to authenticated;

-- ---- تحقق بعد التشغيل ----
-- select column_name from information_schema.columns
--  where table_name = 'mp_gs_transactions' and column_name in ('settled_at','settle_reason');   -- صفان
