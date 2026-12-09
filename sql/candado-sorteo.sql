create or replace function public.cv_es_principal(p_codigo text, v public.convivios)
returns boolean
language sql
immutable
set search_path = public
as $$
  select v.codigo_admin = upper(regexp_replace(coalesce(p_codigo, ''), '[^A-Za-z0-9]', '', 'g'))
$$;

create or replace function public.cv_candado_sorteo(p_codigo text, v public.convivios)
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if v.sorteado_en is not null and not cv_es_principal(p_codigo, v) then
    raise exception 'El sorteo ya se realizó. Solo el organizador principal puede cambiar a los participantes o anular el sorteo.' using errcode = 'P0001';
  end if;
end
$$;

create or replace function public.admin_agregar(p_codigo text, p_nombres text[])
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v public.convivios := cv_admin(p_codigo);
  n text;
  limpio text;
  agregados int := 0;
  repetidos text[] := '{}';
  intento int;
  fijo boolean := v.sorteado_en is not null and not cv_es_principal(p_codigo, v);
begin
  if (select count(*) from public.invitados where convivio_id = v.id) + coalesce(array_length(p_nombres, 1), 0) > 300 then
    raise exception 'Un convivio puede tener hasta 300 invitados' using errcode = 'P0001';
  end if;
  foreach n in array coalesce(p_nombres, '{}') loop
    limpio := ir_limpio(n);
    continue when limpio is null;
    if char_length(limpio) > 60 then
      raise exception 'El nombre «%» excede el máximo de 60 caracteres', left(limpio, 20) using errcode = 'P0001';
    end if;
    if exists (select 1 from public.invitados where convivio_id = v.id and lower(nombre) = lower(limpio)) then
      repetidos := repetidos || limpio;
      continue;
    end if;
    intento := 0;
    loop
      begin
        insert into public.invitados (convivio_id, nombre, codigo, en_intercambio) values (v.id, limpio, ir_codigo(6), not fijo);
        exit;
      exception when unique_violation then
        intento := intento + 1;
        if intento > 5 then raise; end if;
      end;
    end loop;
    agregados := agregados + 1;
  end loop;
  if agregados > 0 and v.sorteado_en is not null and not fijo then
    perform cv_quitar_sorteo(v.id);
  end if;
  return json_build_object('agregados', agregados, 'repetidos', repetidos);
end
$$;

create or replace function public.admin_quitar(p_codigo text, p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v public.convivios := cv_admin(p_codigo);
begin
  perform cv_tocar_organizador(p_codigo, v, p_id);
  if v.sorteado_en is not null and exists (select 1 from public.invitados where id = p_id and convivio_id = v.id and en_intercambio) then
    perform cv_candado_sorteo(p_codigo, v);
    perform cv_quitar_sorteo(v.id);
  end if;
  delete from public.invitados where id = p_id and convivio_id = v.id;
end
$$;

create or replace function public.admin_marcar(p_codigo text, p_id uuid, p_campo text, p_valor boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v public.convivios := cv_admin(p_codigo);
  antes boolean;
begin
  if p_campo = 'cuota_pagada' then
    update public.invitados set cuota_pagada = coalesce(p_valor, false) where id = p_id and convivio_id = v.id;
  elsif p_campo = 'en_intercambio' then
    select en_intercambio into antes from public.invitados where id = p_id and convivio_id = v.id;
    if antes is distinct from coalesce(p_valor, false) then
      perform cv_candado_sorteo(p_codigo, v);
      update public.invitados set en_intercambio = coalesce(p_valor, false) where id = p_id and convivio_id = v.id;
      if v.sorteado_en is not null then perform cv_quitar_sorteo(v.id); end if;
    end if;
  else
    raise exception 'Campo no válido' using errcode = 'P0001';
  end if;
end
$$;

create or replace function public.admin_sortear(p_codigo text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v public.convivios := cv_admin(p_codigo);
begin
  perform cv_candado_sorteo(p_codigo, v);
  perform cv_sortear(v.id);
  update public.convivios set sorteo_programado = null where id = v.id;
end
$$;

create or replace function public.admin_deshacer_sorteo(p_codigo text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v public.convivios := cv_admin(p_codigo);
begin
  perform cv_candado_sorteo(p_codigo, v);
  perform cv_quitar_sorteo(v.id);
end
$$;

do $$
declare
  f record;
  publicas text[] := array['entrar', 'crear_convivio', 'cv_existe', 'juego_ver'];
begin
  for f in
    select p.oid::regprocedure as firma, p.proname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and (p.proname like 'admin\_%' or p.proname like 'yo\_%' or p.proname like 'cv\_%' or p.proname like 'ir\_%' or p.proname in ('entrar', 'crear_convivio', 'juego_ver'))
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.firma);
    if f.proname like 'admin\_%' or f.proname like 'yo\_%' or f.proname = any(publicas) then
      execute format('grant execute on function %s to anon, authenticated', f.firma);
    end if;
  end loop;
end
$$;

notify pgrst, 'reload schema';
