-- =====================================================================
-- 09 - Leitura para o Zabbix (painel extra, somente leitura)
-- O Zabbix chama POST /rest/v1/rpc/zabbix_status com a chave PUBLICA
-- (publishable) + um token proprio de leitura. Nada de chave secreta no Zabbix.
-- O token so permite LER o ultimo estado; nao grava nada.
-- =====================================================================

create table if not exists public.tokens_leitura (
  id          smallint generated always as identity primary key,
  nome        text not null unique,          -- ex.: 'zabbix'
  token_hash  text not null unique,          -- sha256 do token; o token em si nao fica no banco
  ativo       boolean not null default true,
  criado_em   timestamptz not null default now()
);
alter table public.tokens_leitura enable row level security;
revoke all on public.tokens_leitura from anon, authenticated;

-- Gera (ou regenera) o token de um consumidor. Mostra o token UMA vez.
create or replace function public.criar_token_leitura(p_nome text)
returns text language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_token text := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
begin
  insert into public.tokens_leitura (nome, token_hash)
  values (p_nome, encode(sha256(convert_to(v_token, 'UTF8')), 'hex'))
  on conflict (nome) do update set token_hash = excluded.token_hash, ativo = true;
  return v_token;
end $$;
revoke execute on function public.criar_token_leitura(text) from public, anon, authenticated;

-- Ultimo estado de um dispositivo, em formato plano (facil de ler com JSONPath)
create or replace function public.zabbix_status(p_token text, p_dispositivo text default 'esp32-01')
returns jsonb language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  v jsonb;
begin
  if not exists (select 1 from public.tokens_leitura
                  where token_hash = encode(sha256(convert_to(p_token, 'UTF8')), 'hex') and ativo) then
    raise exception 'token de leitura invalido' using errcode = '28000';
  end if;

  select jsonb_build_object(
           'dispositivo',   d.nome,
           'unidade',       d.unidade,
           'recebido_em',   to_char(l.recebido_em at time zone 'America/Cuiaba', 'YYYY-MM-DD HH24:MI:SS'),
           'minutos_atras', round((extract(epoch from (now() - l.recebido_em)) / 60)::numeric, 1),
           'temperatura',   l.temperatura, 'temp_min', l.temp_min, 'temp_max', l.temp_max,
           'umidade',       l.umidade,     'umid_min', l.umid_min, 'umid_max', l.umid_max,
           'amostras',      l.amostras,    'falhas',   l.falhas,
           'rssi',          l.rssi,        'uptime_s', l.uptime_s, 'boot_count', l.boot_count,
           -- estados da regra do TCC (fonte unica da verdade): 0 = normal, 1 = alerta
           'alerta_temp',   case when d.estado_temp = 'alerta' then 1 else 0 end,
           'alerta_umid',   case when d.estado_umid = 'alerta' then 1 else 0 end,
           'sem_dados',     case when d.sem_dados then 1 else 0 end)
    into v
    from public.dispositivos d
    left join lateral (select * from public.leituras
                        where dispositivo_id = d.id and valido
                        order by id desc limit 1) l on true
   where d.nome = p_dispositivo and d.ativo;

  if v is null then
    raise exception 'dispositivo % nao encontrado', p_dispositivo using errcode = 'P0002';
  end if;
  return v;
end $$;
revoke execute on function public.zabbix_status(text, text) from public;
grant execute on function public.zabbix_status(text, text) to anon, authenticated;
