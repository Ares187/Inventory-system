begin;

alter table public.hike_sale_items
  add column if not exists pair_color_choices jsonb;

create or replace function public.confirm_hike_sale_pairs(
  p_sale_item_id bigint, p_employee_id bigint, p_choices jsonb
)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_sale public.hike_sale_items%rowtype;
  v_store_id bigint;
  v_choice record;
  v_remaining integer;
  v_balances jsonb := '{}'::jsonb;
  v_special_count integer := 0;
  v_inventory_product_id bigint;
begin
  perform 1 from public.hike_sync_settings
  where id = 1 and enabled and live_mode for update;
  if not found then raise exception 'Live Hike processing is disabled'; end if;

  select * into v_sale from public.hike_sale_items
  where id = p_sale_item_id for update;
  if not found then raise exception 'Sale not found'; end if;

  if v_sale.pair_color_choices is not null then
    raise exception 'These pairs were already confirmed. Refresh the queue.';
  end if;

  select store_id into v_store_id from public.hike_color_queue_candidates
  where id = p_sale_item_id and expires_at > clock_timestamp();
  if not found or v_sale.quantity is null or v_sale.quantity < 2
    or v_sale.quantity <> trunc(v_sale.quantity) then
    raise exception 'Sale is not eligible for per-pair color confirmation';
  end if;

  if jsonb_typeof(p_choices) is distinct from 'array' then
    raise exception 'Select one color or Special Order for each pair';
  end if;
  if jsonb_array_length(p_choices) <> v_sale.quantity or exists (
    select 1 from jsonb_array_elements(p_choices) as choices(choice)
    where choice <> 'null'::jsonb and (
      jsonb_typeof(choice) <> 'number' or choice::text !~ '^[1-9][0-9]{0,15}$'
    )
  ) then
    raise exception 'Select one color or Special Order for each pair';
  end if;

  select count(*) filter (where choice = 'null'::jsonb)
  into v_special_count
  from jsonb_array_elements(p_choices) as choices(choice);

  -- Take inventory locks in a consistent order. Any failure rolls back the full line.
  for v_choice in
    select choice::text::bigint as product_id, count(*)::integer as quantity
    from jsonb_array_elements(p_choices) as choices(choice)
    where choice <> 'null'::jsonb
    group by 1 order by 1
  loop
    if not exists (
      select 1 from public.hike_color_candidates(v_sale.sku)
      where product_id = v_choice.product_id
    ) then
      raise exception 'Selected variant does not match the approved Hike sale';
    end if;

    update public.inventory
    set quantity = quantity - v_choice.quantity
    where store_id = v_store_id and product_id = v_choice.product_id
      and quantity >= v_choice.quantity
    returning quantity into v_remaining;
    if not found then
      raise exception 'Insufficient stock for the selected colors at the selling store';
    end if;
    if v_choice.quantity = v_sale.quantity then
      v_inventory_product_id := v_choice.product_id;
    end if;
    v_balances := v_balances || jsonb_build_object(v_choice.product_id::text, v_remaining);
  end loop;

  update public.hike_sale_items
  set pair_color_choices = p_choices,
      status = case when v_special_count = quantity then status else 'deducted' end,
      special_order_at = case when v_special_count = quantity then now() end,
      processed_at = case when v_special_count = quantity then processed_at else now() end,
      inventory_product_id = v_inventory_product_id,
      resolved_at = now(),
      resolved_by = p_employee_id
  where id = p_sale_item_id;

  update public.hike_unresolved_sales
  set resolved_at = now(), resolved_by = p_employee_id,
      resolution_notes = 'Employee confirmed each pair on the Hike sale'
  where sale_item_id = p_sale_item_id and resolved_at is null;

  insert into public.activity_log
    (store_id, employee_id, action, entity_type, entity_id, description, metadata)
  values (
    v_store_id, p_employee_id, 'integration.pair_colors_confirmed', 'hike_sale_item',
    p_sale_item_id::text,
    format('%s · %s pair(s) confirmed · %s special order', v_sale.product_name, v_sale.quantity, v_special_count),
    jsonb_build_object('provider', 'Hike', 'details', jsonb_build_object(
      'external_event_id', v_sale.hike_sale_id, 'pair_product_ids', p_choices))
  );

  return jsonb_build_object('success', true, 'storeId', v_store_id, 'balances', v_balances);
end;
$$;

revoke all on function public.confirm_hike_sale_pairs(bigint,bigint,jsonb)
  from public, anon, authenticated;
grant execute on function public.confirm_hike_sale_pairs(bigint,bigint,jsonb)
  to service_role;

-- Require per-pair choices from older tabs as well.
create or replace function public.confirm_hike_sale_color(
  p_sale_item_id bigint, p_product_id bigint, p_employee_id bigint
)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_settings hike_sync_settings%rowtype;
  v_sale hike_sale_items%rowtype;
  v_store_id bigint;
  v_remaining numeric;
begin
  select * into v_settings from hike_sync_settings where id = 1 for update;
  if not found or v_settings.enabled is distinct from true or v_settings.live_mode is distinct from true
    or v_settings.sales_cutoff is null then
    raise exception 'Live Hike processing is disabled';
  end if;

  select * into v_sale from hike_sale_items where id = p_sale_item_id for update;
  if not found or v_sale.status not in ('pending', 'unresolved')
    or v_sale.special_order_at is not null
    or v_sale.color_confirmation_expired_at is not null
    or coalesce(v_sale.feldryva_received_at, v_sale.sale_date) <= clock_timestamp() - interval '24 hours'
    or v_sale.test_mode is distinct from false or v_sale.hike_sale_id like 'TEST-%'
    or trim(coalesce(v_sale.barcode, '')) ~ '^[0-9]{12,14}$'
    or v_sale.sale_date is null or v_sale.sale_date < v_settings.sales_cutoff
    or v_sale.quantity is null or v_sale.quantity <= 0 or v_sale.quantity <> trunc(v_sale.quantity) then
    raise exception 'Sale is not eligible for color confirmation';
  end if;

  if v_sale.quantity > 1 then
    raise exception 'Refresh the queue and select a color for each pair';
  end if;

  if not exists (
    select 1 from hike_color_candidates(v_sale.sku) where product_id = p_product_id
  ) or exists (select 1 from hike_product_mapping hp where hp.hike_sku = v_sale.sku) then
    raise exception 'Selected variant does not match the approved Hike sale';
  end if;

  select store_id into v_store_id from hike_outlet_mapping
  where hike_outlet_id = v_sale.hike_outlet_id and store_id in (1, 2, 3);
  if not found then
    raise exception 'Hike outlet is not mapped to a live store';
  end if;

  update inventory set quantity = quantity - v_sale.quantity
  where store_id = v_store_id and product_id = p_product_id and quantity >= v_sale.quantity
  returning quantity into v_remaining;
  if not found then
    raise exception 'Insufficient inventory at the selling store';
  end if;

  update hike_sale_items
  set status = 'deducted', inventory_product_id = p_product_id,
      processed_at = now(), resolved_at = now(), resolved_by = p_employee_id
  where id = p_sale_item_id;

  update hike_unresolved_sales
  set resolved_at = now(), resolved_by = p_employee_id,
      resolution_notes = 'Employee confirmed the purchased color'
  where sale_item_id = p_sale_item_id and resolved_at is null;

  return jsonb_build_object('success', true, 'storeId', v_store_id, 'remainingQuantity', v_remaining);
end;
$$;

create or replace function public.confirm_hike_special_order(
  p_sale_item_id bigint, p_employee_id bigint
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_sale public.hike_sale_items%rowtype;
  v_store_id bigint;
begin
  perform 1 from public.hike_sync_settings
  where id = 1 and enabled and live_mode for update;
  if not found then raise exception 'Live Hike processing is disabled'; end if;

  select * into v_sale from public.hike_sale_items
  where id = p_sale_item_id for update;
  if not found then raise exception 'Sale not found'; end if;
  if v_sale.quantity > 1 then
    raise exception 'Refresh the queue and make a selection for each pair';
  end if;
  if v_sale.special_order_at is not null then
    return jsonb_build_object('success', true);
  end if;

  select store_id into v_store_id from public.hike_color_queue_candidates
  where id = p_sale_item_id and expires_at > clock_timestamp();
  if not found or v_sale.quantity is null or v_sale.quantity <= 0
    or v_sale.quantity <> trunc(v_sale.quantity) then
    raise exception 'Sale is not eligible for special order confirmation';
  end if;

  update public.hike_sale_items
  set special_order_at = now(), resolved_at = now(), resolved_by = p_employee_id
  where id = p_sale_item_id;

  update public.hike_unresolved_sales
  set resolved_at = now(), resolved_by = p_employee_id, resolution_notes = 'Special order'
  where sale_item_id = p_sale_item_id and resolved_at is null;

  insert into public.activity_log (store_id, employee_id, action, entity_type, entity_id, description, metadata)
  values (v_store_id, p_employee_id, 'integration.special_order_confirmed', 'hike_sale_item',
    p_sale_item_id::text, format('%s · Qty %s · Special order', v_sale.product_name, v_sale.quantity),
    jsonb_build_object('provider', 'Hike', 'details', jsonb_build_object(
      'external_event_id', v_sale.hike_sale_id, 'employee_id', p_employee_id)));

  return jsonb_build_object('success', true);
end;
$$;

commit;
