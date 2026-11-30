-- ============================================================================
-- USER & PERMISSIONS — BATCH 16: محترف اللحوم – رقم الفاتورة المسددة في سند القبض
-- (screen_id = 'meat-guest-sales')  —  يُشغَّل بعد batch 8
-- ============================================================================
-- هذا الملف SQL للتشغيل اليدوي على Supabase SQL Editor فقط (مشروع KFC).
-- لم يُشغَّل من قبل Claude على قاعدة البيانات الفعلية — اختُبر على نسخة Postgres محلية.
-- آمن لإعادة التشغيل (add column if not exists / create or replace).
--
-- ما يضيفه:
--   1) عمود paid_inv في mp_gs_transactions: رقم/أرقام الفواتير التي يسددها سند القبض
--      (نص حر، الأرقام مفصولة بفاصلة). اختياري، والافتراضي فارغ — لا يمس أي حركة قائمة.
--   2) يُحفظ لسندات القبض فقط: أي نوع آخر يُفرَّغ فيه تلقائياً.
--   3) تعديله يمر بنفس قواعد التعديل: سبب إلزامي + سجل تدقيق بالقيمة السابقة والجديدة
--      + تعليم الاعتمادات المتأثرة كـ«بحاجة لإعادة اعتماد».
-- لا يغيّر أي جدول أو سياسة أخرى. الشاشة تعمل قبل تشغيله (تُخفي الحقل) وبعده.
-- ============================================================================

alter table public.mp_gs_transactions add column if not exists paid_inv text not null default '';

-- ---- trigger الحركات (نفس batch 8 + paid_inv) ----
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
  if biz_changed or new.dup_ack is distinct from old.dup_ack then
    if coalesce(btrim(new.modified_reason), '') = '' then raise exception 'سبب التعديل إلزامي'; end if;
  end if;
  new.modified_at := now(); new.modified_by := auth.uid(); new.modified_by_name := public.mp_gs_actor_name();
  return new;
end $$;

-- ---- تعديل حركة (نفس batch 8 + paidInv) ----
create or replace function public.mp_gs_tx_update(p_id text, p_rev int, p_patch jsonb, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t public.mp_gs_transactions;
begin
  if not public.mp_gs_can('INPUT') then raise exception 'صلاحيتك لا تسمح بتعديل الحركات'; end if;
  if coalesce(btrim(p_reason),'') = '' then raise exception 'سبب التعديل إلزامي'; end if;
  select * into t from public.mp_gs_transactions where id = p_id for update;
  if t.id is null then raise exception 'الحركة غير موجودة'; end if;
  if t.rev <> p_rev then raise exception 'تعارض: الحركة عُدّلت من مستخدم آخر. أعد تحميل البيانات.' using errcode = 'PT409'; end if;
  if t.voided_at is not null then raise exception 'لا يمكن تعديل حركة ملغاة. استعدها أولاً.'; end if;
  if (coalesce(p_patch->>'type', t.type), coalesce((p_patch->>'date')::date, t.doc_date), coalesce(p_patch->>'no', t.doc_no),
      coalesce(p_patch->>'cust', t.cust), coalesce(p_patch->>'custStatus', t.cust_status), coalesce((p_patch->>'amount')::numeric, t.amount),
      coalesce(p_patch->>'note', t.note), coalesce((p_patch->>'dupAck')::boolean, t.dup_ack),
      case when coalesce(p_patch->>'type', t.type) = 'pay' then btrim(coalesce(p_patch->>'paidInv', t.paid_inv)) else '' end)
     is not distinct from (t.type, t.doc_date, t.doc_no, t.cust, t.cust_status, t.amount, t.note, t.dup_ack, t.paid_inv) then
    raise exception 'لا يوجد أي تغيير في الحقول القابلة للتعديل';
  end if;
  update public.mp_gs_transactions set
    type        = coalesce(p_patch->>'type', type),
    doc_date    = coalesce((p_patch->>'date')::date, doc_date),
    doc_no      = coalesce(p_patch->>'no', doc_no),
    cust        = coalesce(p_patch->>'cust', cust),
    cust_status = coalesce(p_patch->>'custStatus', cust_status),
    amount      = coalesce((p_patch->>'amount')::numeric, amount),
    note        = coalesce(p_patch->>'note', note),
    dup_ack     = coalesce((p_patch->>'dupAck')::boolean, dup_ack),
    paid_inv    = coalesce(p_patch->>'paidInv', paid_inv),
    rev = rev + 1, modified_reason = p_reason
  where id = p_id returning * into t;
  return to_jsonb(t);
end $$;

-- ---- تحقق بعد التشغيل ----
-- select column_name, data_type, column_default from information_schema.columns
--  where table_name = 'mp_gs_transactions' and column_name = 'paid_inv';   -- صف واحد: text, ''::text
