begin;

alter table public.inventory_movements
  add column if not exists deleted_product jsonb,
  alter column product_id drop not null;

alter table public.hike_sale_items add column if not exists deleted_inventory_product jsonb;

create or replace function public.delete_empty_product_variant(p_product_id bigint)
returns boolean
language plpgsql
set search_path = public
as $$
declare
  snapshot jsonb;
  fk record;
  referenced boolean;
begin
  select to_jsonb(p) into snapshot from public.products p
  where p.id = p_product_id for update;
  if not found then return true; end if;

  perform 1 from public.inventory where product_id = p_product_id for update;
  if exists (select 1 from public.inventory where product_id = p_product_id and quantity <> 0)
  then return false; end if;

  update public.inventory_movements
  set deleted_product = snapshot, product_id = null where product_id = p_product_id;
  update public.hike_sale_items set deleted_inventory_product = snapshot, inventory_product_id = null
  where inventory_product_id = p_product_id;
  delete from public.inventory where product_id = p_product_id;

  -- Preserve other historical rows even when a deployed FK specifies ON DELETE CASCADE.
  for fk in
    select c.conrelid::regclass as child, a.attname as colname
    from pg_constraint c
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
    where c.contype = 'f' and c.confrelid = 'public.products'::regclass
      and c.confdeltype = 'c' and c.confkey = array[
        (select attnum from pg_attribute where attrelid = c.confrelid and attname = 'id')
      ]
  loop
    execute format('select exists(select 1 from %s where %I = $1)', fk.child, fk.colname)
      into referenced using p_product_id;
    if referenced then raise foreign_key_violation using message = 'Variant has linked records'; end if;
  end loop;

  delete from public.products where id = p_product_id;
  return true;
end;
$$;

revoke all on function public.delete_empty_product_variant(bigint) from public, anon, authenticated;
grant execute on function public.delete_empty_product_variant(bigint) to service_role;
commit;
