begin;

-- Keep the existing supervisor threshold setting, with ₱300 as its new default.
insert into public.business_settings(setting_key, setting_value, updated_by_name)
values (
  'order_verification_rules',
  jsonb_build_object(
    'enabled', true,
    'high_value_threshold_php', 300,
    'max_items_per_order', 10,
    'rapid_order_window_minutes', 10,
    'rapid_order_max_count', 2
  ),
  'System Default'
)
on conflict (setting_key) do update
set setting_value = jsonb_set(
  coalesce(public.business_settings.setting_value, '{}'::jsonb),
  '{high_value_threshold_php}', '300'::jsonb, true
), updated_at = now();

create or replace function public.enforce_online_order_confirmation_policy()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  threshold_cents integer := 30000;
  threshold_php integer := 300;
  needs_supervisor boolean := false;
  actor_role text := coalesce(public.aquabest_role(), '');
  reason_list jsonb;
begin
  if new.source is distinct from 'Online' then
    return new;
  end if;

  threshold_cents := threshold_php * 100;

  if tg_op = 'INSERT' then
    if new.status <> 'Pending Confirmation' then
      return new;
    end if;

    reason_list := coalesce(new.manager_verification_reasons, '[]'::jsonb);
    if new.total_cents >= threshold_cents
      and not reason_list @> jsonb_build_array('High-value order') then
      reason_list := reason_list || jsonb_build_array(format('Order total is ₱%s or more', threshold_php));
    end if;
    if lower(coalesce(new.payment_method, '')) = 'cash'
      and new.total_cents < threshold_cents then
      reason_list := reason_list || jsonb_build_array('Cash / COD orders require manager or admin confirmation');
    end if;
    if new.notes ~* '\[Manager Verification Required:' and jsonb_array_length(reason_list) = 0 then
      reason_list := reason_list || jsonb_build_array('Additional order verification required');
    end if;

    if new.total_cents >= threshold_cents
      or lower(coalesce(new.payment_method, '')) = 'cash'
      or new.requires_manager_verification
      or new.manager_verification_status = 'pending'
      or new.notes ~* '\[Manager Verification Required:' then
      new.requires_manager_verification := true;
      new.manager_verification_status := 'pending';
      new.manager_verification_reasons := reason_list;
    else
      new.manager_verification_reasons := reason_list;
    end if;
    return new;
  end if;

  if old.status = 'Pending Confirmation' and new.status = 'Confirmed' then
    needs_supervisor := new.total_cents >= threshold_cents
      or lower(coalesce(new.payment_method, '')) = 'cash'
      or new.requires_manager_verification
      or new.manager_verification_status = 'pending'
      or new.notes ~* '\[Manager Verification Required:';

    if needs_supervisor and actor_role not in ('owner', 'manager') then
      raise exception 'Only a manager or admin can confirm this order'
        using errcode = '42501';
    end if;

    if needs_supervisor then
      new.requires_manager_verification := true;
      new.manager_verification_status := 'approved';
      new.manager_verified_by := coalesce((
        select full_name from public.employees
        where auth_user_id = auth.uid() and status = 'active'
          and role in ('owner', 'manager') limit 1
      ), 'Manager / Admin');
      new.manager_verified_at := now();
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists orders_confirmation_policy on public.orders;
create trigger orders_confirmation_policy
before insert or update of status on public.orders
for each row execute function public.enforce_online_order_confirmation_policy();

create or replace function public.confirm_customer_order_v2(p_order_id text)
returns public.orders
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := auth.uid();
  operator public.employees%rowtype;
  target public.orders%rowtype;
  threshold_php integer := 300;
begin
  if actor is null then
    raise exception 'Sign in before confirming an order' using errcode = '42501';
  end if;

  select * into operator from public.employees
  where auth_user_id = actor and status = 'active'
    and role in ('staff', 'manager', 'owner') for share;
  if not found then
    raise exception 'An active staff, manager, or admin account is required' using errcode = '42501';
  end if;

  select * into target from public.orders where id = p_order_id for update;
  if not found then raise exception 'Order not found'; end if;
  if target.source <> 'Online' then raise exception 'Only customer online orders can be confirmed here'; end if;
  if target.status = 'Confirmed' then return target; end if;
  if target.status <> 'Pending Confirmation' then raise exception 'This order is no longer awaiting confirmation'; end if;

  if operator.role = 'staff' and (
    target.total_cents >= threshold_php * 100
    or lower(coalesce(target.payment_method, '')) not in ('gcash', 'bpi', 'bdo')
    or target.requires_manager_verification
    or target.manager_verification_status = 'pending'
    or target.notes ~* '\[Manager Verification Required:'
  ) then
    raise exception 'Staff may confirm only e-payment orders below ₱% that are not held for manager review', threshold_php
      using errcode = '42501';
  end if;

  update public.orders set status = 'Confirmed', updated_at = now()
  where id = target.id returning * into target;

  insert into public.audit_logs(actor_id, actor_name, actor_role, category, entity_type, entity_id, action, details)
  values(actor, operator.full_name, operator.role, 'Operations', 'order', target.id,
    'customer_order_confirmed', jsonb_build_object(
      'payment_method', target.payment_method,
      'total_cents', target.total_cents,
      'status', target.status
    ));

  return target;
end;
$$;

revoke all on function public.confirm_customer_order_v2(text) from public, anon, authenticated;
grant execute on function public.confirm_customer_order_v2(text) to authenticated;

commit;
