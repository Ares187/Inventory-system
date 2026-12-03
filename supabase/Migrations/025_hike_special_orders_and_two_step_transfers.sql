begin;

alter table public.hike_sale_items add column if not exists special_order_at timestamptz;

create or replace view public.hike_color_queue_candidates as
select s.id, s.hike_sale_id, s.product_name, s.quantity, s.sale_date,
       s.feldryva_received_at, s.sku, m.store_id, st.name as store_name,
       coalesce(s.feldryva_received_at, s.sale_date) + interval '24 hours' as expires_at,
       choices.size, choices.width, choices.products
from public.hike_sale_items s
join public.hike_sync_settings settings on settings.id = 1 and s.sale_date >= settings.sales_cutoff
join public.hike_outlet_mapping m on m.hike_outlet_id = s.hike_outlet_id and m.store_id in (1, 2, 3)
join public.stores st on st.id = m.store_id
cross join lateral (
  select min(c.size) as size, min(c.width) as width,
         jsonb_agg(jsonb_build_object(
           'id', c.product_id, 'color', c.color, 'quantity', coalesce(i.quantity, 0)
         ) order by c.color, c.product_id) as products
  from public.hike_color_candidates(s.sku) c
  left join public.inventory i on i.store_id = m.store_id and i.product_id = c.product_id
) choices
where s.test_mode is false and s.hike_sale_id not like 'TEST-%'
  and s.status in ('pending', 'unresolved') and s.color_confirmation_expired_at is null
  and s.special_order_at is null
  and choices.products is not null
  and trim(coalesce(s.barcode, '')) !~ '^[0-9]{12,14}$'
  and not exists (select 1 from public.hike_product_mapping hp where hp.hike_sku = s.sku);

create or replace function public.expire_pending_hike_colors()
returns void language sql security definer set search_path = public
as $$
  with expired as (
    update public.hike_sale_items s
    set color_confirmation_expired_at = now()
    from public.hike_color_queue_candidates q
    where s.id = q.id and q.expires_at <= now()
      and s.special_order_at is null
      and s.status in ('pending', 'unresolved') and s.color_confirmation_expired_at is null
    returning s.id, q.store_id, s.hike_sale_id, s.product_name, s.sku, s.quantity
  ), closed_review as (
    update public.hike_unresolved_sales u
    set resolved_at = now(), resolution_notes = 'Color confirmation expired after 24 hours'
    from expired e
    where u.sale_item_id = e.id and u.resolved_at is null
  )
  insert into public.activity_log (store_id, action, entity_type, entity_id, description, metadata)
  select store_id, 'integration.color_confirmation_expired', 'hike_sale_item', id::text,
         format('%s · SKU %s · Qty %s. Color was unconfirmed for 24 hours. Stock was not deducted.',
                coalesce(product_name, 'Unknown shoe'), sku, quantity),
         jsonb_build_object('provider', 'Hike', 'details', jsonb_build_object('external_event_id', hike_sale_id))
  from expired;
$$;

create or replace function public.get_hike_review_items()
returns jsonb language sql stable security definer set search_path = public
as $$
  select coalesce(jsonb_agg(to_jsonb(q) order by q.sale_date desc, q.id desc), '[]'::jsonb)
  from (
    select s.id, s.hike_sale_id, s.hike_outlet_id, s.product_name, s.sku,
           s.quantity, s.sale_date, s.test_mode, coalesce(u.reason, '') as reason
    from public.hike_sale_items s
    left join lateral (
      select reason from public.hike_unresolved_sales
      where sale_item_id = s.id and resolved_at is null
      limit 1
    ) u on true
    where s.special_order_at is null and s.status = 'unresolved' and s.test_mode is false
      and s.hike_sale_id not like 'TEST-%' and s.color_confirmation_expired_at is null
      and not exists (select 1 from public.hike_color_queue_candidates q where q.id = s.id)
    order by s.sale_date desc, s.id desc
    limit 500
  ) q;
$$;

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

create table if not exists public.stock_transfers (
  id uuid primary key,
  from_store_id bigint not null references public.stores(id),
  to_store_id bigint not null references public.stores(id),
  product_id bigint references public.products(id) on delete set null,
  quantity integer not null check (quantity > 0),
  checked_out_at timestamptz not null default now(),
  checked_out_by bigint not null references public.employees(id),
  checked_in_at timestamptz,
  checked_in_by bigint references public.employees(id),
  check (from_store_id <> to_store_id),
  check (checked_in_at is not null or product_id is not null)
);
alter table public.stock_transfers enable row level security;
revoke all on public.stock_transfers from public, anon, authenticated;
grant select on public.stock_transfers to service_role;

create or replace function public.check_out_stock_transfer(
  p_id uuid, p_from bigint, p_to bigint, p_product bigint, p_quantity integer, p_employee bigint
) returns void language plpgsql set search_path = '' as $$
declare
  v_transfer public.stock_transfers%rowtype;
begin
  if p_quantity is null or p_quantity <= 0 or p_from = p_to then
    raise exception 'Choose different stores and a positive quantity';
  end if;

  select * into v_transfer from public.stock_transfers where id = p_id;
  if not found then
    perform 1 from public.products where id = p_product and active for share;
    if not found then raise exception 'Choose an active variant'; end if;
    if (select count(*) from public.stores where id in (p_from, p_to) and active) <> 2 then
      raise exception 'Choose two active stores';
    end if;

    insert into public.stock_transfers
      (id, from_store_id, to_store_id, product_id, quantity, checked_out_by)
    values (p_id, p_from, p_to, p_product, p_quantity, p_employee)
    on conflict (id) do nothing;
    if found then
      perform public.adjust_inventory(p_from, p_product, -p_quantity, 'transfer_out',
        'Transfer check-out ' || p_id::text, p_employee);
      return;
    end if;
    select * into v_transfer from public.stock_transfers where id = p_id;
  end if;

  if (v_transfer.from_store_id, v_transfer.to_store_id, v_transfer.product_id,
      v_transfer.quantity, v_transfer.checked_out_by)
    is distinct from (p_from, p_to, p_product, p_quantity, p_employee) then
    raise exception 'This transfer request was already used';
  end if;
end;
$$;

create or replace function public.check_in_stock_transfer(p_id uuid, p_store bigint, p_employee bigint)
returns void language plpgsql set search_path = '' as $$
declare
  v_transfer public.stock_transfers%rowtype;
begin
  select * into v_transfer from public.stock_transfers where id = p_id for update;
  if not found or v_transfer.to_store_id is distinct from p_store then
    raise exception 'Transfer does not belong to the selected destination';
  end if;
  if v_transfer.checked_in_at is not null then return; end if;

  insert into public.inventory (store_id, product_id, quantity)
  values (p_store, v_transfer.product_id, 0)
  on conflict (store_id, product_id) do nothing;

  perform public.adjust_inventory(p_store, v_transfer.product_id, v_transfer.quantity,
    'transfer_in', 'Transfer check-in ' || p_id::text, p_employee);

  update public.stock_transfers
  set checked_in_at = now(), checked_in_by = p_employee
  where id = p_id;
end;
$$;

-- Both transfer writes run as the service role through the authenticated routes.
grant insert, update on public.stock_transfers to service_role;
revoke all on function public.confirm_hike_special_order(bigint,bigint),
  public.check_out_stock_transfer(uuid,bigint,bigint,bigint,integer,bigint),
  public.check_in_stock_transfer(uuid,bigint,bigint) from public, anon, authenticated;
grant execute on function public.confirm_hike_special_order(bigint,bigint),
  public.check_out_stock_transfer(uuid,bigint,bigint,bigint,integer,bigint),
  public.check_in_stock_transfer(uuid,bigint,bigint) to service_role;

commit;
