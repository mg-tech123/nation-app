-- ============================================================
--  NATION OPS · Ajuste v12
--  Nueva gestión contable: libro de movimientos (fin_ledger)
--  - Reinicia la contabilidad en 0 (NO toca pedidos ni usuarios)
--  - Ingreso automático cuando un pedido pasa a "completado"
--  - Egreso automático cuando se marca pagado al booster
--  - Movimientos manuales (comisiones, ajustes, retiros…)
--  - Tipo de cambio por defecto: 1655
--  Pegá TODO en Supabase > SQL Editor > New query > Run
-- ============================================================

-- ---------- CONFIG: tipo de cambio + fecha de reinicio ----------
alter table public.fin_config add column if not exists ledger_start timestamptz;

insert into public.fin_config (id, usd_rate, ledger_start)
values (1, 1655, now())
on conflict (id) do update
  set usd_rate = 1655,
      ledger_start = coalesce(public.fin_config.ledger_start, now());

-- ---------- LIBRO DE MOVIMIENTOS ----------
-- Todos los montos en PESOS (los servicios en USD se convierten al TC vigente
-- al momento del movimiento; el original queda guardado en amount_orig/currency).
--   amount        = monto del movimiento (+ ingreso / − egreso)
--   cuenta_delta  = cuánto suma/resta al "dinero en cuenta" (lo que se debe a boosters)
--   pozo_delta    = cuánto suma/resta al "pozo" (ganancia del proyecto)
create table if not exists public.fin_ledger (
  id            bigint generated always as identity primary key,
  created_at    timestamptz not null default now(),
  entry_date    date not null default current_date,
  kind          text not null check (kind in ('ingreso','pago_booster','manual')),
  order_id      bigint references public.orders(id) on delete cascade,
  service       text,
  person        text,
  concept       text,
  currency      text not null default 'ars',
  amount_orig   numeric,
  fx_rate       numeric,
  amount        numeric not null default 0,
  cuenta_delta  numeric not null default 0,
  pozo_delta    numeric not null default 0,
  off_balance   boolean not null default false,  -- pago de un servicio previo al reinicio
  created_by    uuid default auth.uid()
);
create unique index if not exists fin_ledger_auto_uniq
  on public.fin_ledger (order_id, kind) where kind in ('ingreso','pago_booster');
create index if not exists fin_ledger_date_idx on public.fin_ledger (entry_date desc);

alter table public.fin_ledger enable row level security;
drop policy if exists fin_ledger_admin on public.fin_ledger;
create policy fin_ledger_admin on public.fin_ledger for all
  using (public.is_admin()) with check (public.is_admin());

-- ---------- SINCRONIZACIÓN AUTOMÁTICA DESDE PEDIDOS ----------
create or replace function public.fin_sync_order(o public.orders) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_start   timestamptz;
  v_rate    numeric;
  v_ing     public.fin_ledger%rowtype;
  v_pay     public.fin_ledger%rowtype;
  v_fx      numeric;
  v_amount  numeric;
  v_cuenta  numeric;
  v_paid    numeric;
  v_is_usd  boolean;
  v_in_book boolean;
begin
  select ledger_start, coalesce(usd_rate, 1655) into v_start, v_rate from public.fin_config where id = 1;
  v_rate := coalesce(v_rate, 1655);
  v_is_usd := coalesce(o.currency, 'ars') = 'usd' and o.usd_amount is not null;

  -- Pedidos importados como histórico o no completados: sin movimientos automáticos
  if o.status <> 'completed' or coalesce(o.client_name, '') = 'Histórico' then
    delete from public.fin_ledger where order_id = o.id and kind in ('ingreso','pago_booster');
    return;
  end if;

  -- ¿El servicio se completó después del reinicio? (si no, no entra al balance)
  v_in_book := v_start is null or coalesce(o.completed_at, now()) >= v_start;

  -- ===== INGRESO =====
  select * into v_ing from public.fin_ledger where order_id = o.id and kind = 'ingreso';
  if v_in_book then
    v_fx := coalesce(v_ing.fx_rate, case when v_is_usd then v_rate else null end);
    if v_is_usd then
      v_amount := round(coalesce(o.usd_amount, 0) * v_fx);
      v_cuenta := case when o.booster_id is null then 0 else round(coalesce(o.booster_pay, 0) * v_fx) end;
    else
      v_amount := coalesce(o.price, 0);
      v_cuenta := case when o.booster_id is null then 0 else coalesce(o.booster_pay, 0) end;
    end if;

    if v_ing.id is null then
      insert into public.fin_ledger (entry_date, kind, order_id, service, person, concept, currency, amount_orig, fx_rate, amount, cuenta_delta, pozo_delta, created_by)
      values (coalesce(o.completed_at, now())::date, 'ingreso', o.id, o.service, o.client_name,
              case when o.is_refund then 'Devolución' else 'Servicio completado' end,
              case when v_is_usd then 'usd' else 'ars' end,
              case when v_is_usd then o.usd_amount else o.price end,
              v_fx, v_amount, v_cuenta, v_amount - v_cuenta, null)
      returning * into v_ing;
    else
      update public.fin_ledger set
        service = o.service, person = o.client_name,
        currency = case when v_is_usd then 'usd' else 'ars' end,
        amount_orig = case when v_is_usd then o.usd_amount else o.price end,
        fx_rate = v_fx, amount = v_amount, cuenta_delta = v_cuenta, pozo_delta = v_amount - v_cuenta
      where id = v_ing.id
      returning * into v_ing;
    end if;
  else
    delete from public.fin_ledger where id = v_ing.id;
    v_ing := null;
  end if;

  -- ===== PAGO AL BOOSTER =====
  select * into v_pay from public.fin_ledger where order_id = o.id and kind = 'pago_booster';
  if not coalesce(o.booster_paid, false) or o.booster_id is null then
    if v_pay.id is not null then delete from public.fin_ledger where id = v_pay.id; end if;
    return;
  end if;

  -- Pagos de servicios completados antes del reinicio: solo se registran si se pagan después del reinicio
  if not v_in_book and v_start is not null and coalesce(o.booster_paid_at, now()) < v_start then
    if v_pay.id is not null then delete from public.fin_ledger where id = v_pay.id; end if;
    return;
  end if;

  v_fx := coalesce(v_pay.fx_rate, v_rate);
  if o.booster_paid_ars is not null then
    v_paid := o.booster_paid_ars;
  elsif o.booster_paid_usd is not null then
    v_paid := round(o.booster_paid_usd * v_fx);
  elsif v_is_usd then
    v_paid := round(coalesce(o.booster_pay, 0) * v_fx);
  else
    v_paid := coalesce(o.booster_pay, 0);
  end if;

  if v_pay.id is null then
    insert into public.fin_ledger (entry_date, kind, order_id, service, person, concept, currency, amount_orig, fx_rate, amount, cuenta_delta, pozo_delta, off_balance, created_by)
    values (coalesce(o.booster_paid_at, now())::date, 'pago_booster', o.id, o.service, o.booster_name,
            case when v_in_book then 'Pago al booster' else 'Pago al booster (servicio previo al reinicio)' end,
            coalesce(o.booster_paid_ccy, 'ars'),
            case when o.booster_paid_ccy = 'usd' then o.booster_paid_usd else coalesce(o.booster_paid_ars, v_paid) end,
            v_fx, -v_paid,
            case when v_in_book then -coalesce(v_ing.cuenta_delta, 0) else 0 end,
            case when v_in_book then coalesce(v_ing.cuenta_delta, 0) - v_paid else 0 end,
            not v_in_book, null);
  else
    update public.fin_ledger set
      entry_date = coalesce(o.booster_paid_at, now())::date,
      service = o.service, person = o.booster_name,
      currency = coalesce(o.booster_paid_ccy, 'ars'),
      amount_orig = case when o.booster_paid_ccy = 'usd' then o.booster_paid_usd else coalesce(o.booster_paid_ars, v_paid) end,
      fx_rate = v_fx, amount = -v_paid,
      cuenta_delta = case when v_in_book then -coalesce(v_ing.cuenta_delta, 0) else 0 end,
      pozo_delta   = case when v_in_book then coalesce(v_ing.cuenta_delta, 0) - v_paid else 0 end,
      off_balance  = not v_in_book
    where id = v_pay.id;
  end if;
end; $$;

create or replace function public.fin_orders_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.fin_sync_order(new);
  return null;
end; $$;

drop trigger if exists orders_fin_sync on public.orders;
create trigger orders_fin_sync
  after insert or update on public.orders
  for each row execute function public.fin_orders_trg();

-- ============================================================
--  OPCIONAL — borrar las tablas contables viejas.
--  La app nueva ya no las usa. Es IRREVERSIBLE: corrélo solo cuando
--  hayas probado la versión nueva y no necesites esos datos.
-- ------------------------------------------------------------
-- drop table if exists public.fin_expenses;
-- drop table if exists public.fin_conversions;
-- drop table if exists public.fin_adjustments;
-- ============================================================
