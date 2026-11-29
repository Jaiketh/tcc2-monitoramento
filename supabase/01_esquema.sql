-- =====================================================================
-- TCC-II - Monitoramento ambiental de CPD
-- Esquema do Supabase: leituras, regras e alertas avaliados no banco.
-- Executar inteiro no SQL Editor do Supabase (roda como "postgres").
--
-- Fluxo:
--   ESP32 --POST /rest/v1/rpc/registrar_leitura--> leituras
--   trigger trg_avaliar_regras (a cada leitura valida)
--     -> desvio persistente? grava em "alertas" e chama o webhook do n8n (pg_net)
--   n8n -> Telegram -> rpc confirmar_alerta (grava o horario de envio)
-- =====================================================================

create extension if not exists pg_net;   -- chamadas HTTP assincronas a partir do banco

-- ---------------------------------------------------------------- Tabelas
create table if not exists public.dispositivos (
  id          smallint generated always as identity primary key,
  nome        text not null unique,                 -- ex.: esp32-01
  unidade     text not null,                        -- localidade/filial monitorada
  token_hash  text not null unique,                 -- sha256 do token; o token em si nunca fica no banco
  ativo       boolean not null default true,
  estado      text not null default 'normal' check (estado in ('normal', 'alerta')),
  criado_em   timestamptz not null default now()
);

create table if not exists public.leituras (
  id               bigint generated always as identity primary key,
  dispositivo_id   smallint not null references public.dispositivos(id),
  boot_count       integer  not null,               -- quantas vezes o ESP32 ja ligou
  seq              integer  not null,               -- sequencia dentro do boot (lacunas = perdas)
  lido_em          timestamptz,                     -- hora da leitura no ESP32 (NTP); nula se sem relogio
  recebido_em      timestamptz not null default clock_timestamp(),
  temperatura      numeric(4,1),                    -- graus Celsius, 1 casa decimal
  umidade          numeric(4,1),                    -- % UR, 1 casa decimal
  valido           boolean  not null,
  tentativas       smallint,
  uptime_s         integer,
  wifi_reconnects  integer,
  rssi             smallint,
  unique (dispositivo_id, boot_count, seq),         -- reenvio da mesma leitura vira HTTP 409, nao duplicata
  check (valido = (temperatura is not null and umidade is not null))
);
create index if not exists leituras_disp_id_idx on public.leituras (dispositivo_id, id desc);
create index if not exists leituras_recebido_idx on public.leituras (recebido_em);

-- Uma unica linha de configuracao das regras (faixas ASHRAE TC 9.9 / TIA-942-C)
create table if not exists public.regras (
  id                     smallint primary key default 1 check (id = 1),
  temp_min               numeric(4,1) not null default 18.0,
  temp_max               numeric(4,1) not null default 27.0,
  umid_min               numeric(4,1),                        -- opcional; o TCC-I usa so o limite maximo
  umid_max               numeric(4,1) not null default 70.0,
  leituras_consecutivas  smallint     not null default 3 check (leituras_consecutivas >= 1),
  margem_critica_temp    numeric(4,1) not null default 3.0,   -- desvio acima disso = severidade "critica"
  margem_critica_umid    numeric(4,1) not null default 10.0,
  minutos_sem_dados      smallint     not null default 5,     -- dispositivo calado por mais tempo = alerta
  webhook_url            text,                                -- URL do Webhook do n8n (https)
  webhook_secret         text                                 -- enviado no cabecalho x-webhook-secret
);
insert into public.regras (id) values (1) on conflict (id) do nothing;

create table if not exists public.alertas (
  id                   bigint generated always as identity primary key,
  dispositivo_id       smallint not null references public.dispositivos(id),
  leitura_id           bigint references public.leituras(id),
  tipo                 text not null check (tipo in ('desvio', 'normalizado', 'sem_dados')),
  severidade           text not null check (severidade in ('info', 'atencao', 'critica')),
  motivo               text not null,
  temperatura          numeric(4,1),
  umidade              numeric(4,1),
  detectado_em         timestamptz not null default clock_timestamp(),
  net_request_id       bigint,                      -- id da chamada pg_net (ver net._http_response)
  status               text not null default 'pendente' check (status in ('pendente', 'enviado', 'falhou')),
  enviado_em           timestamptz,                 -- preenchido pelo n8n apos o Telegram confirmar
  telegram_message_id  bigint
);
create index if not exists alertas_detectado_idx on public.alertas (detectado_em);

-- ---------------------------------------------------------------- Regra de desvio
-- Retorna o motivo do desvio, ou null se a leitura esta dentro das faixas.
create or replace function public.motivo_desvio(t numeric, u numeric, r public.regras)
returns text language sql immutable as $$
  select nullif(concat_ws('; ',
    case when t > r.temp_max then format('temperatura %s °C acima de %s °C', t, r.temp_max) end,
    case when t < r.temp_min then format('temperatura %s °C abaixo de %s °C', t, r.temp_min) end,
    case when u > r.umid_max then format('umidade %s%% acima de %s%%', u, r.umid_max) end,
    case when r.umid_min is not null and u < r.umid_min
         then format('umidade %s%% abaixo de %s%%', u, r.umid_min) end
  ), '')
$$;

create or replace function public.severidade_desvio(t numeric, u numeric, r public.regras)
returns text language sql immutable as $$
  select case
    when t > r.temp_max + r.margem_critica_temp
      or t < r.temp_min - r.margem_critica_temp
      or u > r.umid_max + r.margem_critica_umid
      or (r.umid_min is not null and u < r.umid_min - r.margem_critica_umid)
    then 'critica' else 'atencao' end
$$;

-- Grava o alerta e dispara o webhook do n8n (assincrono: sai apos o COMMIT).
create or replace function public.disparar_alerta(
  p_disp public.dispositivos, p_leitura_id bigint, p_tipo text, p_severidade text,
  p_motivo text, p_t numeric, p_u numeric)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.regras;
  v_id bigint;
  v_detectado timestamptz;
  v_req bigint;
begin
  select * into r from public.regras where id = 1;

  insert into public.alertas (dispositivo_id, leitura_id, tipo, severidade, motivo, temperatura, umidade)
  values (p_disp.id, p_leitura_id, p_tipo, p_severidade, p_motivo, p_t, p_u)
  returning id, detectado_em into v_id, v_detectado;

  if r.webhook_url is not null then
    select net.http_post(
      url     := r.webhook_url,
      body    := jsonb_build_object(
                   'alerta_id', v_id, 'tipo', p_tipo, 'severidade', p_severidade,
                   'motivo', p_motivo, 'dispositivo', p_disp.nome, 'unidade', p_disp.unidade,
                   'temperatura', p_t, 'umidade', p_u, 'detectado_em', v_detectado),
      headers := jsonb_build_object('Content-Type', 'application/json',
                                    'x-webhook-secret', coalesce(r.webhook_secret, ''))
    ) into v_req;
    update public.alertas set net_request_id = v_req where id = v_id;
  end if;
  return v_id;
end $$;

-- ---------------------------------------------------------------- Trigger
-- Maquina de dois estados por dispositivo, com persistencia minima:
--   normal -> alerta     : as ultimas N leituras validas estao TODAS fora da faixa
--   alerta -> normal     : as ultimas N leituras validas estao TODAS dentro da faixa
-- Assim um pico isolado do DHT22 nao vira alerta, e nao chegam alertas repetidos.
create or replace function public.avaliar_regras()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.regras;
  d public.dispositivos;
  v_qtd int;
  v_todas_fora boolean;
  v_todas_dentro boolean;
  v_motivo text;
begin
  if not new.valido then
    return null;
  end if;

  select * into r from public.regras where id = 1;
  select * into d from public.dispositivos where id = new.dispositivo_id for update;  -- serializa por dispositivo

  select count(*),
         bool_and(public.motivo_desvio(x.temperatura, x.umidade, r) is not null),
         bool_and(public.motivo_desvio(x.temperatura, x.umidade, r) is null)
    into v_qtd, v_todas_fora, v_todas_dentro
    from (select temperatura, umidade
            from public.leituras
           where dispositivo_id = new.dispositivo_id and valido
           order by id desc
           limit r.leituras_consecutivas) x;

  if v_qtd < r.leituras_consecutivas then
    return null;  -- ainda nao ha leituras suficientes para decidir
  end if;

  v_motivo := public.motivo_desvio(new.temperatura, new.umidade, r);

  if d.estado = 'normal' and v_todas_fora then
    update public.dispositivos set estado = 'alerta' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'desvio',
              public.severidade_desvio(new.temperatura, new.umidade, r),
              v_motivo, new.temperatura, new.umidade);
  elsif d.estado = 'alerta' and v_todas_dentro then
    update public.dispositivos set estado = 'normal' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'normalizado', 'info',
              'condicoes voltaram para a faixa recomendada', new.temperatura, new.umidade);
  end if;

  return null;
end $$;

drop trigger if exists trg_avaliar_regras on public.leituras;
create trigger trg_avaliar_regras
  after insert on public.leituras
  for each row execute function public.avaliar_regras();

-- ---------------------------------------------------------------- RPCs
-- Chamada pelo ESP32. O token identifica o dispositivo; token invalido = HTTP 403.
create or replace function public.registrar_leitura(
  p_token text, p_boot_count integer, p_seq integer, p_lido_em timestamptz,
  p_temperatura numeric, p_umidade numeric, p_valido boolean,
  p_tentativas smallint default null, p_uptime_s integer default null,
  p_wifi_reconnects integer default null, p_rssi smallint default null)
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

  insert into public.leituras (dispositivo_id, boot_count, seq, lido_em, temperatura, umidade,
                               valido, tentativas, uptime_s, wifi_reconnects, rssi)
  values (v_disp, p_boot_count, p_seq, p_lido_em,
          case when p_valido then p_temperatura end, case when p_valido then p_umidade end,
          p_valido, p_tentativas, p_uptime_s, p_wifi_reconnects, p_rssi)
  returning id into v_id;
  return v_id;
end $$;

-- Chamada pelo n8n (com a chave service_role) depois que o Telegram confirma o envio.
create or replace function public.confirmar_alerta(
  p_alerta_id bigint, p_telegram_message_id bigint default null, p_sucesso boolean default true)
returns void language sql security definer set search_path = public, pg_temp as $$
  update public.alertas
     set status = case when p_sucesso then 'enviado' else 'falhou' end,
         enviado_em = case when p_sucesso then clock_timestamp() end,
         telegram_message_id = p_telegram_message_id
   where id = p_alerta_id;
$$;

-- Executar no SQL Editor para cadastrar um ESP32. Mostra o token UMA vez: copie para o config.h.
create or replace function public.cadastrar_dispositivo(p_nome text, p_unidade text)
returns text language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_token text := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
begin
  insert into public.dispositivos (nome, unidade, token_hash)
  values (p_nome, p_unidade, encode(sha256(convert_to(v_token, 'UTF8')), 'hex'));
  return v_token;
end $$;

-- Verificacao periodica: dispositivo sem enviar dados tambem e uma falha a alertar.
create or replace function public.verificar_sem_dados()
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.regras;
  d public.dispositivos;
  v_ultima timestamptz;
  v_n int := 0;
begin
  select * into r from public.regras where id = 1;
  for d in select * from public.dispositivos where ativo loop
    select max(recebido_em) into v_ultima from public.leituras where dispositivo_id = d.id;
    if v_ultima is not null
       and v_ultima < now() - make_interval(mins => r.minutos_sem_dados)
       and not exists (select 1 from public.alertas a
                        where a.dispositivo_id = d.id and a.tipo = 'sem_dados'
                          and a.detectado_em > v_ultima) then
      perform public.disparar_alerta(d, null, 'sem_dados', 'critica',
                format('sem leituras desde %s', to_char(v_ultima at time zone 'America/Cuiaba',
                                                         'DD/MM HH24:MI')),
                null, null);
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end $$;

-- ---------------------------------------------------------------- Seguranca
-- Nenhuma tabela e acessivel diretamente pela API publica: so a RPC registrar_leitura.
alter table public.dispositivos enable row level security;
alter table public.leituras     enable row level security;
alter table public.regras       enable row level security;
alter table public.alertas      enable row level security;

revoke all on public.dispositivos, public.leituras, public.regras, public.alertas
  from anon, authenticated;

revoke execute on function public.registrar_leitura(text, integer, integer, timestamptz, numeric, numeric,
  boolean, smallint, integer, integer, smallint) from public;
revoke execute on function public.confirmar_alerta(bigint, bigint, boolean) from public, anon, authenticated;
revoke execute on function public.cadastrar_dispositivo(text, text)         from public, anon, authenticated;
revoke execute on function public.verificar_sem_dados()                     from public, anon, authenticated;
revoke execute on function public.disparar_alerta(public.dispositivos, bigint, text, text, text, numeric, numeric)
  from public, anon, authenticated;

grant execute on function public.registrar_leitura(text, integer, integer, timestamptz, numeric, numeric,
  boolean, smallint, integer, integer, smallint) to anon, authenticated;
grant execute on function public.confirmar_alerta(bigint, bigint, boolean) to service_role;
