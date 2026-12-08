-- ============================================================
-- PAMUSIKA — Product sizes, bulk pricing, and the change float.
-- Run ONCE in Supabase → SQL Editor → New query → paste → Run.
-- Safe to run again.
-- ============================================================

-- One product, several sizes sharing one stock. Each size says how much of
-- that stock it uses, e.g. stock counted in kg: 250g uses 0.25, 10kg uses 10.
--   [{"label":"250g","price":2.5,"uses":0.25}, {"label":"1kg","price":8,"uses":1}]
alter table products add column if not exists sizes jsonb;

-- Bulk pricing: the WHOLE quantity gets the rate of the band it falls in.
--   [{"min":10,"price":0.925}, {"min":50,"price":0.92}]  (below 10 = products.price)
alter table products add column if not exists price_tiers jsonb;

-- Which size a sale was, and exactly how much stock it took — so editing or
-- reversing it puts back the right amount even if the size's "uses" changes.
alter table sales add column if not exists size_label text;
alter table sales add column if not exists stock_used numeric;

-- The change float given to a seller in the morning and handed back at cash-up.
alter table day_reports add column if not exists float_amount numeric not null default 0;

-- ------------------------------------------------------------
-- Pricing rules, in one place. The app mirrors these exactly for display.
-- ------------------------------------------------------------
create or replace function pamusika_unit_price(prod products, q numeric, p_size text)
returns numeric language plpgsql stable as $$
declare
  sz jsonb;
  tier jsonb;
  best_min numeric := null;
  best_price numeric := null;
begin
  if p_size is not null then
    select s into sz from jsonb_array_elements(coalesce(prod.sizes, '[]'::jsonb)) s
      where s->>'label' = p_size limit 1;
    if sz is null then raise exception 'Size "%" not found for %', p_size, prod.name; end if;
    return (sz->>'price')::numeric;
  end if;
  for tier in select * from jsonb_array_elements(coalesce(prod.price_tiers, '[]'::jsonb)) loop
    if (tier->>'min')::numeric <= abs(q)
       and (best_min is null or (tier->>'min')::numeric > best_min) then
      best_min := (tier->>'min')::numeric;
      best_price := (tier->>'price')::numeric;
    end if;
  end loop;
  return coalesce(best_price, prod.price);
end; $$;

create or replace function pamusika_stock_used(prod products, q numeric, p_size text)
returns numeric language plpgsql stable as $$
declare sz jsonb;
begin
  if p_size is null then return q; end if;
  select s into sz from jsonb_array_elements(coalesce(prod.sizes, '[]'::jsonb)) s
    where s->>'label' = p_size limit 1;
  return q * coalesce((sz->>'uses')::numeric, 1);
end; $$;

-- ------------------------------------------------------------
-- Record a sale. Same signature as before; each item may now carry "size".
--   p_items: [{"product_id":"...","qty":2,"size":"1kg"}, {"product_id":"...","qty":50}]
-- ------------------------------------------------------------
create or replace function record_invoice(p_items jsonb, p_seller text, p_customer text, p_phone text, p_sold_at timestamptz default null)
returns text
language plpgsql security definer as $$
declare
  item jsonb;
  prod products;
  q numeric;
  sz text;
  up numeric;
  tot numeric;
  used numeric;
  inv text;
  ts timestamptz := coalesce(p_sold_at, now());
begin
  inv := 'INV-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6));

  for item in select * from jsonb_array_elements(p_items) loop
    select * into prod from products where id = (item->>'product_id')::uuid for update;
    if not found then raise exception 'A product was not found'; end if;
    q := (item->>'qty')::numeric;
    sz := nullif(item->>'size', '');
    up := pamusika_unit_price(prod, q, sz);
    tot := round(up * q, 2);
    used := pamusika_stock_used(prod, q, sz);
    update products set qty = qty - used where id = prod.id;   -- may go negative on purpose
    insert into sales (product_id, product_name, seller_name, qty, unit_price, total, tithe, business_id,
                       invoice_no, customer_name, customer_phone, sold_at, size_label, stock_used)
    values (prod.id,
      case when sz is null then prod.name else prod.name || ' (' || sz || ')' end,
      p_seller, q, up, tot, round(tot * prod.tithe_pct / 100, 2), prod.business_id,
      inv, p_customer, p_phone, ts, sz, used);
  end loop;

  return inv;
end; $$;

-- ------------------------------------------------------------
-- Edit an invoice: replace all its lines. Same signature as before.
--   p_items: [{"product_id":"...","packs":2,"size":"1kg"}, ...]
-- Also fixes: decimal quantities, keeping the original seller, and keeping
-- the original date (it used to reset to "now" and save "admin-edit").
-- ------------------------------------------------------------
create or replace function edit_invoice(p_invoice_no text, p_items jsonb, p_customer text, p_phone text)
returns void
language plpgsql security definer as $$
declare
  first_sale sales;
  old_sale sales;
  item jsonb;
  prod products;
  q numeric;
  sz text;
  up numeric;
  tot numeric;
  used numeric;
begin
  select * into first_sale from sales where invoice_no = p_invoice_no order by sold_at limit 1;
  if not found then raise exception 'Invoice not found'; end if;

  -- return stock from the existing lines (exactly what each one took)
  for old_sale in select * from sales where invoice_no = p_invoice_no loop
    if old_sale.product_id is not null then
      update products set qty = qty + coalesce(old_sale.stock_used, old_sale.qty) where id = old_sale.product_id;
    end if;
  end loop;

  delete from sales where invoice_no = p_invoice_no;

  for item in select * from jsonb_array_elements(p_items) loop
    select * into prod from products where id = (item->>'product_id')::uuid for update;
    if not found then raise exception 'A product was not found'; end if;
    q := coalesce(item->>'packs', item->>'qty')::numeric;
    if q <> 0 then
      sz := nullif(item->>'size', '');
      up := pamusika_unit_price(prod, q, sz);
      tot := round(up * q, 2);
      used := pamusika_stock_used(prod, q, sz);
      update products set qty = qty - used where id = prod.id;
      insert into sales (product_id, product_name, seller_name, qty, unit_price, total, tithe, business_id,
                         invoice_no, customer_name, customer_phone, sold_at, size_label, stock_used)
      values (prod.id,
        case when sz is null then prod.name else prod.name || ' (' || sz || ')' end,
        first_sale.seller_name, q, up, tot, round(tot * prod.tithe_pct / 100, 2), prod.business_id,
        p_invoice_no, p_customer, p_phone, first_sale.sold_at, sz, used);
    end if;
  end loop;
end; $$;
