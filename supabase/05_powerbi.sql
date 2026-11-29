-- =====================================================================
-- 05 - Acesso somente leitura para o Power BI
-- Cria o schema "relatorios" com views prontas (horario de MT) e um usuario
-- que so enxerga essas views. As tabelas originais continuam bloqueadas.
-- ANTES DE RODAR: troque TROQUE_ESTA_SENHA por uma senha forte.
-- =====================================================================

create schema if not exists relatorios;
revoke all on schema relatorios from public;

-- Leituras, com data/hora local (Cuiaba) e telemetria
create or replace view relatorios.leituras as
select l.id,
       d.nome                                        as dispositivo,
       d.unidade,
       (l.recebido_em at time zone 'America/Cuiaba') as data_hora,
       (l.recebido_em at time zone 'America/Cuiaba')::date as data,
       l.temperatura,
       l.umidade,
       l.valido,
       l.boot_count,
       l.seq,
       l.wifi_reconnects,
       l.rssi,
       l.uptime_s
  from public.leituras l
  join public.dispositivos d on d.id = l.dispositivo_id;

-- Alertas, com latencia e marcacao do que entra na analise
create or replace view relatorios.alertas as
select a.id,
       d.nome                                          as dispositivo,
       d.unidade,
       a.tipo,
       a.severidade,
       a.motivo,
       a.temperatura,
       a.umidade,
       (a.detectado_em at time zone 'America/Cuiaba')  as detectado_em,
       (a.enviado_em   at time zone 'America/Cuiaba')  as enviado_em,
       round(extract(epoch from (a.enviado_em - a.detectado_em))::numeric, 2) as latencia_s,
       a.status,
       (a.motivo not like 'TESTE MANUAL%' and a.id > 13) as considerar_na_analise
  from public.alertas a
  join public.dispositivos d on d.id = a.dispositivo_id;

-- Limites atuais (para linhas de referencia nos graficos)
create or replace view relatorios.limites as
select temp_min, temp_max, umid_max, umid_min,
       histerese_temp, histerese_umid, leituras_consecutivas
  from public.regras where id = 1;

-- Usuario do Power BI (so leitura, so no schema relatorios)
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'powerbi_leitura') then
    create role powerbi_leitura login password 'TROQUE_ESTA_SENHA';
  else
    alter role powerbi_leitura login password 'TROQUE_ESTA_SENHA';
  end if;
end $$;

grant usage on schema relatorios to powerbi_leitura;
grant select on all tables in schema relatorios to powerbi_leitura;
alter default privileges in schema relatorios grant select on tables to powerbi_leitura;
