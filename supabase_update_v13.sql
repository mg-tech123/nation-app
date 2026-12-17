-- ============================================================
--  NATION OPS · Ajuste v13
--  - Super admin (contacto@eloboostnation.com): único que ve Logs,
--    crea/edita admins y cambia el tipo de cambio.
--  - Tabla de logs (app_logs) con registro automático de los cambios importantes.
--  Requiere haber corrido antes supabase_update_v12.sql.
--  Pegá TODO en Supabase > SQL Editor > New query > Run
-- ============================================================

-- ---------- SUPER ADMIN ----------
create or replace function public.is_super_admin() returns boolean
language sql security definer set search_path = public stable as $$
  select lower(coalesce(auth.jwt() ->> 'email', '')) = 'contacto@eloboostnation.com'
     and exists (select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;

-- ---------- TABLA DE LOGS ----------
create table if not exists public.app_logs (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  actor_id    uuid,
  actor_name  text,
  actor_email text,
  actor_role  text,
  action      text not null,
  entity      text,
  entity_id   text,
  detail      text,
  meta        jsonb
);
create index if not exists app_logs_created_idx on public.app_logs (created_at desc);
create index if not exists app_logs_action_idx  on public.app_logs (action);
create index if not exists app_logs_actor_idx   on public.app_logs (actor_id);

alter table public.app_logs enable row level security;
drop policy if exists app_logs_select_super on public.app_logs;
create policy app_logs_select_super on public.app_logs for select using (public.is_super_admin());
-- sin policies de insert/update/delete: solo escriben las funciones de abajo (security definer)

-- Escribe un log. Nunca hace fallar la operación que lo dispara.
create or replace function public.app_log(p_action text, p_entity text, p_entity_id text, p_detail text,
                                          p_meta jsonb default null, p_actor uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_actor uuid := coalesce(p_actor, auth.uid()); v_p public.profiles%rowtype;
begin
  begin
    if v_actor is not null then select * into v_p from public.profiles where id = v_actor; end if;
    insert into public.app_logs (actor_id, actor_name, actor_email, actor_role, action, entity, entity_id, detail, meta)
    values (v_actor,
            coalesce(nullif(v_p.full_name, ''), case when v_actor is null then 'Sistema' else null end),
            coalesce(v_p.email, auth.jwt() ->> 'email'),
            v_p.role, p_action, p_entity, p_entity_id, left(p_detail, 500), p_meta);
  exception when others then
    null;
  end;
end; $$;

-- Eventos que manda la app (inicio/cierre de sesión, cambio de contraseña, credenciales editadas por un admin)
create or replace function public.log_event(p_action text, p_detail text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return; end if;
  if p_action in ('login', 'logout', 'password_change') then
    perform public.app_log(p_action, 'sesion', null, p_detail);
  elsif p_action = 'credenciales_editadas' and public.is_admin() then
    perform public.app_log(p_action, 'usuario', null, p_detail);
  end if;
end; $$;
grant execute on function public.log_event(text, text) to authenticated;

-- ---------- GUARDAS: roles admin y tipo de cambio ----------
-- Solo el super admin puede convertir a alguien en admin o quitarle el rol.
create or replace function public.guard_admin_role() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (new.role = 'admin') is distinct from (old.role = 'admin') and not public.is_super_admin() and auth.uid() is not null then
    new.role := old.role;
  end if;
  return new;
end; $$;
drop trigger if exists profiles_guard_admin on public.profiles;
create trigger profiles_guard_admin before update on public.profiles
  for each row execute function public.guard_admin_role();

-- Solo el super admin puede borrar a un admin, y nadie puede borrar al super admin desde la app.
create or replace function public.guard_admin_delete() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return old; end if;
  if lower(coalesce(old.email, '')) = 'contacto@eloboostnation.com' then
    raise exception 'No se puede eliminar al administrador principal';
  end if;
  if old.role = 'admin' and not public.is_super_admin() then
    raise exception 'Solo el administrador principal puede eliminar administradores';
  end if;
  return old;
end; $$;
drop trigger if exists profiles_guard_admin_delete on public.profiles;
create trigger profiles_guard_admin_delete before delete on public.profiles
  for each row execute function public.guard_admin_delete();

-- Solo el super admin cambia el tipo de cambio.
create or replace function public.guard_usd_rate() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_super_admin() then
    if tg_op = 'INSERT' or new.usd_rate is distinct from old.usd_rate then
      raise exception 'Solo el administrador principal puede cambiar el tipo de cambio';
    end if;
  end if;
  return new;
end; $$;
drop trigger if exists fin_config_guard_rate on public.fin_config;
create trigger fin_config_guard_rate before insert or update on public.fin_config
  for each row execute function public.guard_usd_rate();

-- ---------- FORMATO PARA LOS TEXTOS DE LOS LOGS ----------
create or replace function public.log_ars(n numeric) returns text language sql immutable as $$
  select case when n is null then '—' else (case when n < 0 then '−' else '' end) || '$' || replace(to_char(abs(round(n)), 'FM999,999,999,990'), ',', '.') end;
$$;
create or replace function public.log_usd(n numeric) returns text language sql immutable as $$
  select case when n is null then '—' else 'US$' || replace(replace(replace(to_char(n, 'FM999,999,990.00'), ',', '#'), '.', ','), '#', '.') end;
$$;
create or replace function public.log_svc(s text) returns text language sql immutable as $$
  select case s when 'eloboost' then 'Eloboost' when 'duoboost' then 'DuoBoost' when 'coaching' then 'Coaching'
    when 'single_match' then 'Single match' when 'placements' then 'Placements' when 'tft' then 'TFT'
    when 'cuenta' then 'Venta de cuenta' when 'combo' then 'Combo' else coalesce(s, '') end;
$$;

-- ---------- AUDITORÍA: USUARIOS ----------
create or replace function public.log_profiles() returns trigger
language plpgsql security definer set search_path = public as $$
declare who text;
begin
  if tg_op = 'INSERT' then
    perform public.app_log('registro', 'usuario', new.id::text,
      coalesce(nullif(new.full_name, ''), new.email) || ' se registró como ' || new.role || coalesce(' (' || new.email || ')', ''),
      null, coalesce(auth.uid(), new.id));
    return new;
  elsif tg_op = 'DELETE' then
    perform public.app_log('usuario_eliminado', 'usuario', old.id::text,
      'Se eliminó a ' || coalesce(nullif(old.full_name, ''), old.email, 'usuario') || ' (' || old.role || ')');
    return old;
  end if;
  who := coalesce(nullif(new.full_name, ''), new.email, 'usuario');
  if new.role is distinct from old.role then
    perform public.app_log('rol_cambiado', 'usuario', new.id::text, who || ': rol ' || old.role || ' → ' || new.role);
  end if;
  if new.status is distinct from old.status then
    perform public.app_log(
      case when old.status = 'pending' and new.status = 'active' then 'booster_aprobado'
           when new.status = 'disabled' then 'usuario_deshabilitado'
           when new.status = 'active' then 'usuario_habilitado'
           else 'estado_cambiado' end,
      'usuario', new.id::text, who || ': estado ' || old.status || ' → ' || new.status);
  end if;
  if new.cut is distinct from old.cut then
    perform public.app_log('corte_cambiado', 'usuario', new.id::text,
      who || ': corte ' || round(coalesce(old.cut, 0) * 100) || '% → ' || round(coalesce(new.cut, 0) * 100) || '%');
  end if;
  if (to_jsonb(new) ->> 'cbu') is distinct from (to_jsonb(old) ->> 'cbu') then
    perform public.app_log('perfil_editado', 'usuario', new.id::text,
      who || ': alias/CBU ' || coalesce(to_jsonb(old) ->> 'cbu', '—') || ' → ' || coalesce(to_jsonb(new) ->> 'cbu', '—'));
  end if;
  if new.email is distinct from old.email then
    perform public.app_log('perfil_editado', 'usuario', new.id::text,
      who || ': email ' || coalesce(old.email, '—') || ' → ' || coalesce(new.email, '—'));
  end if;
  if (to_jsonb(new) ->> 'pay_currency') is distinct from (to_jsonb(old) ->> 'pay_currency') then
    perform public.app_log('perfil_editado', 'usuario', new.id::text,
      who || ': cobra en ' || upper(coalesce(to_jsonb(new) ->> 'pay_currency', 'ars')));
  end if;
  return new;
end; $$;
drop trigger if exists profiles_log on public.profiles;
create trigger profiles_log after insert or update or delete on public.profiles
  for each row execute function public.log_profiles();

-- ---------- AUDITORÍA: PEDIDOS ----------
create or replace function public.log_orders() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  ref text; amt text; me uuid := auth.uid();
begin
  if tg_op = 'DELETE' then
    perform public.app_log('pedido_eliminado', 'pedido', old.id::text,
      '#' || old.id || ' · ' || public.log_svc(old.service) || ' · ' || coalesce(old.client_name, '—'));
    return old;
  end if;

  ref := '#' || new.id || ' · ' || public.log_svc(new.service) || ' · ' || coalesce(new.client_name, '—');
  amt := case when coalesce(new.currency, 'ars') = 'usd' then public.log_usd(coalesce(new.usd_amount, 0)) else public.log_ars(coalesce(new.price, 0)) end;

  if tg_op = 'INSERT' then
    if coalesce(new.client_name, '') = 'Histórico' then return new; end if;  -- importación masiva: no se loguea fila por fila
    perform public.app_log(case when new.service = 'cuenta' then 'venta_cuenta' else 'pedido_creado' end,
      'pedido', new.id::text, ref || ' · ' || amt);
    return new;
  end if;

  -- cambios de estado
  if new.status is distinct from old.status then
    if old.status = 'pending' and new.status = 'available' then
      perform public.app_log('pedido_validado', 'pedido', new.id::text, ref || ' · ' || amt);
    elsif new.status = 'in_progress' and old.status <> 'in_progress' then
      if me is not null and me = new.booster_id then
        perform public.app_log('servicio_tomado', 'pedido', new.id::text, ref || ' · tomado por ' || coalesce(new.booster_name, '—'));
      else
        perform public.app_log('servicio_asignado', 'pedido', new.id::text, ref || ' · asignado a ' || coalesce(new.booster_name, '—'));
      end if;
    elsif old.status = 'in_progress' and new.status = 'available' then
      perform public.app_log('servicio_devuelto', 'pedido', new.id::text, ref || ' · devuelto por ' || coalesce(old.booster_name, '—'));
    elsif new.status = 'completed' then
      perform public.app_log('servicio_finalizado', 'pedido', new.id::text, ref || ' · booster ' || coalesce(new.booster_name, '—'));
    elsif new.status = 'cancelled' then
      perform public.app_log('pedido_cancelado', 'pedido', new.id::text, ref);
    else
      perform public.app_log('pedido_editado', 'pedido', new.id::text, ref || ' · estado ' || old.status || ' → ' || new.status);
    end if;
  elsif new.booster_id is distinct from old.booster_id and new.booster_id is not null then
    perform public.app_log('servicio_reasignado', 'pedido', new.id::text,
      ref || ' · ' || coalesce(old.booster_name, 'sin booster') || ' → ' || coalesce(new.booster_name, '—'));
  end if;

  -- pagos al booster
  if coalesce(new.booster_paid, false) and not coalesce(old.booster_paid, false) then
    perform public.app_log('pago_booster', 'pedido', new.id::text, ref || ' · ' || coalesce(new.booster_name, '—') || ' · ' ||
      case when new.booster_paid_ccy = 'usd' then public.log_usd(coalesce(new.booster_paid_usd, new.booster_pay, 0))
           else public.log_ars(coalesce(new.booster_paid_ars, new.booster_pay, 0)) end);
  elsif coalesce(old.booster_paid, false) and not coalesce(new.booster_paid, false) then
    perform public.app_log('pago_revertido', 'pedido', new.id::text, ref || ' · ' || coalesce(new.booster_name, '—'));
  elsif coalesce(new.booster_paid, false) and (new.booster_paid_ars is distinct from old.booster_paid_ars or new.booster_paid_usd is distinct from old.booster_paid_usd) then
    perform public.app_log('pago_booster', 'pedido', new.id::text, ref || ' · pago editado · ' ||
      case when new.booster_paid_ccy = 'usd' then public.log_usd(coalesce(new.booster_paid_usd, 0)) else public.log_ars(coalesce(new.booster_paid_ars, 0)) end);
  end if;

  -- cambios de montos fuera de un pago (edición manual del admin)
  if not (coalesce(new.booster_paid, false) is distinct from coalesce(old.booster_paid, false))
     and (new.price is distinct from old.price or new.usd_amount is distinct from old.usd_amount
          or (new.booster_pay is distinct from old.booster_pay and new.status = old.status and new.booster_id is not distinct from old.booster_id
              and new.booster_paid_ars is not distinct from old.booster_paid_ars and new.booster_paid_usd is not distinct from old.booster_paid_usd)) then
    perform public.app_log('pedido_editado', 'pedido', new.id::text, ref || ' · precio ' ||
      case when coalesce(new.currency, 'ars') = 'usd' then public.log_usd(coalesce(old.usd_amount, 0)) || ' → ' || public.log_usd(coalesce(new.usd_amount, 0))
           else public.log_ars(coalesce(old.price, 0)) || ' → ' || public.log_ars(coalesce(new.price, 0)) end ||
      case when new.booster_pay is distinct from old.booster_pay
           then ' · pago booster ' || coalesce(old.booster_pay, 0) || ' → ' || coalesce(new.booster_pay, 0) else '' end);
  end if;

  -- reseña del cliente
  if new.survey_rating is not null and old.survey_rating is null then
    perform public.app_log('resena', 'pedido', new.id::text, ref || ' · ' || new.survey_rating || '★');
  end if;
  return new;
end; $$;
drop trigger if exists orders_log on public.orders;
create trigger orders_log after insert or update or delete on public.orders
  for each row execute function public.log_orders();

-- ---------- AUDITORÍA: CONTABLE ----------
create or replace function public.log_ledger() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' and new.kind = 'manual' then
    perform public.app_log('movimiento_manual', 'contable', new.id::text,
      coalesce(new.concept, '') || ' · ' || case when new.amount >= 0 then '+' else '' end || public.log_ars(new.amount) ||
      ' · ' || case when new.pozo_delta <> 0 then 'pozo' else 'cuenta' end || coalesce(' · ' || new.person, ''));
  elsif tg_op = 'DELETE' and old.kind = 'manual' then
    perform public.app_log('movimiento_eliminado', 'contable', old.id::text,
      coalesce(old.concept, '') || ' · ' || public.log_ars(old.amount) || coalesce(' · ' || old.person, ''));
  end if;
  return null;
end; $$;
drop trigger if exists fin_ledger_log on public.fin_ledger;
create trigger fin_ledger_log after insert or delete on public.fin_ledger
  for each row execute function public.log_ledger();

create or replace function public.log_fin_config() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and new.usd_rate is distinct from old.usd_rate then
    perform public.app_log('tipo_cambio', 'contable', null, 'Tipo de cambio ' || public.log_ars(old.usd_rate) || ' → ' || public.log_ars(new.usd_rate));
  end if;
  return null;
end; $$;
drop trigger if exists fin_config_log on public.fin_config;
create trigger fin_config_log after update on public.fin_config
  for each row execute function public.log_fin_config();

-- ---------- AUDITORÍA: CUENTAS Y PROMOS ----------
create or replace function public.log_account_requests() returns trigger
language plpgsql security definer set search_path = public as $$
declare j jsonb; o jsonb; ref text;
begin
  j := to_jsonb(new);
  ref := coalesce(j ->> 'account_title', 'cuenta') || ' · ' || coalesce(j ->> 'client_name', '—');
  if tg_op = 'INSERT' then
    perform public.app_log('compra_cuenta_solicitada', 'cuenta', j ->> 'id', ref);
  else
    o := to_jsonb(old);
    if (j ->> 'status') is distinct from (o ->> 'status') then
      perform public.app_log(case j ->> 'status' when 'validated' then 'compra_cuenta_validada'
                                                  when 'rejected' then 'compra_cuenta_rechazada'
                                                  else 'compra_cuenta_estado' end,
        'cuenta', j ->> 'id', ref || ' · ' || coalesce(o ->> 'status', '—') || ' → ' || coalesce(j ->> 'status', '—'));
    end if;
  end if;
  return null;
end; $$;

create or replace function public.log_promos() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform public.app_log('promo_creada', 'promo', to_jsonb(new) ->> 'id', 'Código ' || coalesce(to_jsonb(new) ->> 'code', '—'));
  elsif tg_op = 'DELETE' then
    perform public.app_log('promo_eliminada', 'promo', to_jsonb(old) ->> 'id', 'Código ' || coalesce(to_jsonb(old) ->> 'code', '—'));
  elsif (to_jsonb(new) ->> 'active') is distinct from (to_jsonb(old) ->> 'active') then
    perform public.app_log('promo_editada', 'promo', to_jsonb(new) ->> 'id', 'Código ' || coalesce(to_jsonb(new) ->> 'code', '—') ||
      case when (to_jsonb(new) ->> 'active')::boolean then ' activado' else ' desactivado' end);
  end if;
  return null;
end; $$;

do $$ begin
  if to_regclass('public.account_requests') is not null then
    execute 'drop trigger if exists account_requests_log on public.account_requests';
    execute 'create trigger account_requests_log after insert or update on public.account_requests for each row execute function public.log_account_requests()';
  end if;
  if to_regclass('public.promo_codes') is not null then
    execute 'drop trigger if exists promo_codes_log on public.promo_codes';
    execute 'create trigger promo_codes_log after insert or update or delete on public.promo_codes for each row execute function public.log_promos()';
  end if;
end $$;
