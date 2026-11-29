-- =====================================================================
-- 06 - Melhorias antes da coleta oficial (08/10/2026)
--   a) Leituras com media, minima, maxima e valor instantaneo do minuto
--      (o firmware amostra a cada 5 s; "temperatura"/"umidade" = MEDIA)
--   b) Alertas independentes por grandeza (temperatura e umidade)
--   c) Funcao status_atual() para o comando /status do Telegram
-- =====================================================================

-- ---------------------------------------------------------------- a) colunas novas
alter table public.leituras
  add column if not exists temp_min  numeric(4,1),
  add column if not exists temp_max  numeric(4,1),
  add column if not exists temp_inst numeric(4,1),
  add column if not exists umid_min  numeric(4,1),
  add column if not exists umid_max  numeric(4,1),
  add column if not exists umid_inst numeric(4,1),
  add column if not exists amostras  smallint,
  add column if not exists falhas    smallint;

comment on column public.leituras.temperatura is 'Media das amostras validas do minuto (°C)';
comment on column public.leituras.umidade     is 'Media das amostras validas do minuto (% UR)';

-- ---------------------------------------------------------------- b) estado por grandeza
alter table public.dispositivos
  add column if not exists estado_temp text not null default 'normal'
    check (estado_temp in ('normal', 'alerta')),
  add column if not exists estado_umid text not null default 'normal'
    check (estado_umid in ('normal', 'alerta'));
update public.dispositivos set estado_temp = 'normal', estado_umid = 'normal', estado = 'normal';

alter table public.alertas
  add column if not exists grandeza text check (grandeza in ('temperatura', 'umidade'));

-- Regras por grandeza
create or replace function public.motivo_temp(t numeric, r public.regras)
returns text language sql immutable as $$
  select case
    when t > r.temp_max then format('temperatura %s °C acima de %s °C', t, r.temp_max)
    when t < r.temp_min then format('temperatura %s °C abaixo de %s °C', t, r.temp_min)
  end
$$;

create or replace function public.motivo_umid(u numeric, r public.regras)
returns text language sql immutable as $$
  select case
    when u > r.umid_max then format('umidade %s%% acima de %s%%', u, r.umid_max)
    when r.umid_min is not null and u < r.umid_min then format('umidade %s%% abaixo de %s%%', u, r.umid_min)
  end
$$;

create or replace function public.severidade_temp(t numeric, r public.regras)
returns text language sql immutable as $$
  select case when t > r.temp_max + r.margem_critica_temp or t < r.temp_min - r.margem_critica_temp
              then 'critica' else 'atencao' end
$$;

create or replace function public.severidade_umid(u numeric, r public.regras)
returns text language sql immutable as $$
  select case when u > r.umid_max + r.margem_critica_umid
                or (r.umid_min is not null and u < r.umid_min - r.margem_critica_umid)
              then 'critica' else 'atencao' end
$$;

create or replace function public.temp_com_folga(t numeric, r public.regras)
returns boolean language sql immutable as $$
  select t >= r.temp_min + r.histerese_temp and t <= r.temp_max - r.histerese_temp
$$;

create or replace function public.umid_com_folga(u numeric, r public.regras)
returns boolean language sql immutable as $$
  select u <= r.umid_max - r.histerese_umid
     and (r.umid_min is null or u >= r.umid_min + r.histerese_umid)
$$;

-- disparar_alerta ganha o parametro "grandeza" (recriada para evitar sobrecarga ambigua)
drop function if exists public.disparar_alerta(public.dispositivos, bigint, text, text, text, numeric, numeric);
create or replace function public.disparar_alerta(
  p_disp public.dispositivos, p_leitura_id bigint, p_tipo text, p_severidade text,
  p_motivo text, p_t numeric, p_u numeric, p_grandeza text default null)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.regras;
  v_id bigint;
  v_detectado timestamptz;
  v_req bigint;
begin
  select * into r from public.regras where id = 1;

  insert into public.alertas (dispositivo_id, leitura_id, tipo, severidade, motivo, temperatura, umidade, grandeza)
  values (p_disp.id, p_leitura_id, p_tipo, p_severidade, p_motivo, p_t, p_u, p_grandeza)
  returning id, detectado_em into v_id, v_detectado;

  if r.webhook_url is not null then
    select net.http_post(
      url     := r.webhook_url,
      body    := jsonb_build_object(
                   'alerta_id', v_id, 'tipo', p_tipo, 'grandeza', p_grandeza, 'severidade', p_severidade,
                   'motivo', p_motivo, 'dispositivo', p_disp.nome, 'unidade', p_disp.unidade,
                   'temperatura', p_t, 'umidade', p_u, 'detectado_em', v_detectado),
      headers := jsonb_build_object('Content-Type', 'application/json',
                                    'x-webhook-secret', coalesce(r.webhook_secret, ''))
    ) into v_req;
    update public.alertas set net_request_id = v_req where id = v_id;
  end if;
  return v_id;
end $$;
revoke execute on function public.disparar_alerta(public.dispositivos, bigint, text, text, text, numeric, numeric, text)
  from public, anon, authenticated;

-- Trigger: duas maquinas de estado independentes (temperatura e umidade)
create or replace function public.avaliar_regras()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.regras;
  d public.dispositivos;
  v_qtd int;
  v_t_fora boolean; v_t_folga boolean;
  v_u_fora boolean; v_u_folga boolean;
begin
  if not new.valido then
    return null;
  end if;

  select * into r from public.regras where id = 1;
  select * into d from public.dispositivos where id = new.dispositivo_id for update;

  select count(*),
         bool_and(public.motivo_temp(x.temperatura, r) is not null),
         bool_and(public.temp_com_folga(x.temperatura, r)),
         bool_and(public.motivo_umid(x.umidade, r) is not null),
         bool_and(public.umid_com_folga(x.umidade, r))
    into v_qtd, v_t_fora, v_t_folga, v_u_fora, v_u_folga
    from (select temperatura, umidade
            from public.leituras
           where dispositivo_id = new.dispositivo_id and valido
           order by id desc
           limit r.leituras_consecutivas) x;

  if v_qtd < r.leituras_consecutivas then
    return null;
  end if;

  -- Temperatura
  if d.estado_temp = 'normal' and v_t_fora then
    update public.dispositivos set estado_temp = 'alerta' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'desvio', public.severidade_temp(new.temperatura, r),
              public.motivo_temp(new.temperatura, r), new.temperatura, new.umidade, 'temperatura');
  elsif d.estado_temp = 'alerta' and v_t_folga then
    update public.dispositivos set estado_temp = 'normal' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'normalizado', 'info',
              format('temperatura voltou para a faixa recomendada (%s a %s °C, com folga)',
                     r.temp_min + r.histerese_temp, r.temp_max - r.histerese_temp),
              new.temperatura, new.umidade, 'temperatura');
  end if;

  -- Umidade
  if d.estado_umid = 'normal' and v_u_fora then
    update public.dispositivos set estado_umid = 'alerta' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'desvio', public.severidade_umid(new.umidade, r),
              public.motivo_umid(new.umidade, r), new.temperatura, new.umidade, 'umidade');
  elsif d.estado_umid = 'alerta' and v_u_folga then
    update public.dispositivos set estado_umid = 'normal' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'normalizado', 'info',
              format('umidade voltou para a faixa recomendada (ate %s%%, com folga)',
                     r.umid_max - r.histerese_umid),
              new.temperatura, new.umidade, 'umidade');
  end if;

  return null;
end $$;

-- ---------------------------------------------------------------- RPC de leitura (nova assinatura)
drop function if exists public.registrar_leitura(text, integer, integer, timestamptz, numeric, numeric,
  boolean, smallint, integer, integer, smallint);
create or replace function public.registrar_leitura(
  p_token text, p_boot_count integer, p_seq integer, p_lido_em timestamptz,
  p_temperatura numeric, p_umidade numeric, p_valido boolean,
  p_tentativas smallint default null, p_uptime_s integer default null,
  p_wifi_reconnects integer default null, p_rssi smallint default null,
  p_temp_min numeric default null, p_temp_max numeric default null, p_temp_inst numeric default null,
  p_umid_min numeric default null, p_umid_max numeric default null, p_umid_inst numeric default null,
  p_amostras smallint default null, p_falhas smallint default null)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_disp smallint;
  v_id bigint;
begin
  select id into v_disp from public.dispositivos
   where token_hash = encode(sha256(convert_to(p_token, 'UTF8')), 'hex') and ativo;
  if v_disp is null then
    raise exception 'token de dispositivo invalido' using errcode = '28000';
  end if;

  insert into public.leituras (dispositivo_id, boot_count, seq, lido_em, temperatura, umidade, valido,
                               tentativas, uptime_s, wifi_reconnects, rssi,
                               temp_min, temp_max, temp_inst, umid_min, umid_max, umid_inst, amostras, falhas)
  values (v_disp, p_boot_count, p_seq, p_lido_em,
          case when p_valido then p_temperatura end, case when p_valido then p_umidade end, p_valido,
          p_tentativas, p_uptime_s, p_wifi_reconnects, p_rssi,
          p_temp_min, p_temp_max, p_temp_inst, p_umid_min, p_umid_max, p_umid_inst, p_amostras, p_falhas)
  returning id into v_id;
  return v_id;
end $$;
revoke execute on function public.registrar_leitura(text, integer, integer, timestamptz, numeric, numeric,
  boolean, smallint, integer, integer, smallint, numeric, numeric, numeric, numeric, numeric, numeric,
  smallint, smallint) from public;
grant execute on function public.registrar_leitura(text, integer, integer, timestamptz, numeric, numeric,
  boolean, smallint, integer, integer, smallint, numeric, numeric, numeric, numeric, numeric, numeric,
  smallint, smallint) to anon, authenticated;

-- ---------------------------------------------------------------- c) /status
create or replace function public.status_atual()
returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'dispositivo', d.nome, 'unidade', d.unidade,
           'data_hora', to_char(l.recebido_em at time zone 'America/Cuiaba', 'DD/MM/YYYY HH24:MI:SS'),
           'minutos_atras', round((extract(epoch from (now() - l.recebido_em)) / 60)::numeric, 1),
           'temperatura', l.temperatura, 'temp_min', l.temp_min, 'temp_max', l.temp_max,
           'umidade', l.umidade, 'umid_min', l.umid_min, 'umid_max', l.umid_max,
           'estado_temp', d.estado_temp, 'estado_umid', d.estado_umid, 'sem_dados', d.sem_dados)
         order by d.id), '[]'::jsonb)
    from public.dispositivos d
    left join lateral (select * from public.leituras
                        where dispositivo_id = d.id and valido
                        order by id desc limit 1) l on true
   where d.ativo
$$;
revoke execute on function public.status_atual() from public, anon, authenticated;
grant execute on function public.status_atual() to service_role;
