begin;
create or replace function public.edit_variant_details(p_id bigint, p_original jsonb, p_details jsonb)
returns void language plpgsql set search_path = public as $$
declare
  v products%rowtype;
  m shoe_models%rowtype;
  original_model bigint;
begin
  lock table products in share row exclusive mode;
  select * into strict v from products where id = p_id and active;
  if jsonb_typeof(p_original) is distinct from 'object'
     or not (p_original ?& array['id','upc','internal_sku','shoe_model_id','retail_price','size','width','gender','color','brand','model','version'])
     or not (to_jsonb(v) @> p_original) then
    raise exception 'Variant changed. Refresh and reopen Edit.' using errcode = '40001';
  end if;
  original_model := v.shoe_model_id;
  v.color := nullif(trim(p_details->>'color'), '');
  v.size := nullif(trim(p_details->>'size'), '');
  v.width := nullif(trim(p_details->>'width'), '');
  v.gender := nullif(trim(p_details->>'gender'), '');
  v.upc := nullif(trim(p_details->>'upc'), '');
  v.internal_sku := nullif(trim(p_details->>'internal_sku'), '');
  if coalesce(trim(p_details->>'retail_price'),'') !~ '^[0-9]+(\.[0-9]{1,2})?$' then
    raise exception 'Enter a nonnegative retail price with up to two decimal places.';
  end if;
  v.retail_price := trim(p_details->>'retail_price')::numeric;
  if v.color is null or v.size is null or v.width is null or v.gender is null then
    raise exception 'Color, size, width, and gender are required.';
  end if;
  if v.upc is distinct from (p_original->>'upc') and v.upc !~ '^[0-9]{8,14}$' then
    raise exception 'UPC must contain 8 to 14 digits.';
  end if;
  v.shoe_model_id := (p_details->>'shoe_model_id')::bigint;
  if original_model is distinct from v.shoe_model_id then
    select * into m from shoe_models where id=v.shoe_model_id and active for share;
    if not found then raise exception 'Select an approved catalog model.'; end if;
    v.brand := m.brand;
    v.model := m.model;
    v.version := m.version;
  end if;
  if exists (select 1 from products x where x.id <> p_id and (
    (v.upc is not null and (x.upc = v.upc or
      (length(v.upc) between 12 and 14 and length(x.upc) between 12 and 14 and lpad(x.upc,14,'0') = lpad(v.upc,14,'0'))))
    or (lower(trim(x.brand)), lower(trim(x.model)), lower(trim(coalesce(x.version,''))), lower(trim(x.gender)),
        lower(trim(x.size)), lower(trim(x.width)), lower(trim(x.color))) =
       (lower(v.brand), lower(v.model), lower(coalesce(v.version,'')), lower(v.gender),
        lower(v.size), lower(v.width), lower(v.color)))) then
    raise exception 'Duplicate variant or UPC' using errcode='23505';
  end if;
  update products set brand=v.brand, model=v.model, version=v.version, shoe_model_id=v.shoe_model_id,
    color=v.color, size=v.size, width=v.width, gender=v.gender, upc=v.upc,
    internal_sku=v.internal_sku, retail_price=v.retail_price where id=p_id;
end;
$$;
revoke all on function public.edit_variant_details(bigint,jsonb,jsonb) from public, anon, authenticated;
grant execute on function public.edit_variant_details(bigint,jsonb,jsonb) to service_role;
commit;
