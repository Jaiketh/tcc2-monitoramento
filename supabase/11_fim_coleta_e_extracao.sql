-- =====================================================================
-- 11 - Fim da coleta oficial + visões para extração dos resultados
-- Fim oficial: 26/10/2026 08:45 (UTC-04, America/Cuiaba) = 12:45 UTC
-- Janela da análise: 09/10/2026 11:00 -> 26/10/2026 08:45 (UTC-04)
--
-- O que faz:
--   a) grava dispositivos.coleta_fim (o início já está em coleta_inicio);
--   b) cria o schema "analise" (NÃO exposto pela API) com duas visões:
--        analise.leituras_coleta  -> leituras da janela oficial, com
--                                    horário em MT e marcação de espúrio
--        analise.alertas_todos    -> todos os alertas (os testes ficam
--                                    depois do fim e são separados na análise)
--   c) mostra um resumo rápido para conferência.
--
-- Não altera leituras, alertas, regras nem o trigger.
-- =====================================================================

-- ------------------------------------------------------------ a) fim
alter table public.dispositivos
  add column if not exists coleta_fim timestamptz;

update public.dispositivos
   set coleta_fim = timestamptz '2026-10-26 12:45:00+00'
 where id = 1;

-- ------------------------------------------------------------ b) visões
create schema if not exists analise;
revoke all on schema analise from public, anon, authenticated;

create or replace view analise.leituras_coleta as
select l.id,
       l.boot_count,
       l.seq,
       to_char(l.lido_em     at time zone 'America/Cuiaba', 'YYYY-MM-DD HH24:MI:SS') as lido_mt,
       to_char(l.recebido_em at time zone 'America/Cuiaba', 'YYYY-MM-DD HH24:MI:SS') as recebido_mt,
       extract(epoch from (l.recebido_em - l.lido_em))::numeric(10,1)                 as atraso_s,
       l.valido,
       l.temperatura, l.temp_min, l.temp_max, l.temp_inst,
       l.umidade,     l.umid_min, l.umid_max, l.umid_inst,
       l.ponto_orvalho,
       l.amostras, l.falhas, l.tentativas,
       l.uptime_s, l.wifi_reconnects, l.rssi,
       (l.temp_min < 0 or l.umid_min < 35)                                           as espurio
  from public.leituras l
  join public.dispositivos d on d.id = l.dispositivo_id
 where l.dispositivo_id = 1
   and l.recebido_em >= d.coleta_inicio
   and l.recebido_em <  d.coleta_fim
 order by l.id;

create or replace view analise.alertas_todos as
select a.* from public.alertas a order by a.id;

revoke all on all tables in schema analise from public, anon, authenticated;

-- ------------------------------------------------------------ c) conferência
select d.coleta_inicio at time zone 'America/Cuiaba' as inicio_mt,
       d.coleta_fim    at time zone 'America/Cuiaba' as fim_mt,
       (select count(*) from analise.leituras_coleta)                 as leituras,
       (select count(*) from analise.leituras_coleta where valido)    as validas,
       (select count(*) from analise.leituras_coleta where espurio)   as espurias,
       (select count(distinct boot_count) from analise.leituras_coleta) as inicializacoes,
       round(extract(epoch from (d.coleta_fim - d.coleta_inicio)) / 60) as minutos_esperados
  from public.dispositivos d
 where d.id = 1;

-- ---------------------------------------------------------------------
-- EXPORTAR (depois de rodar o script):
--   Table Editor -> seletor de schema (canto superior esquerdo) -> "analise"
--   -> abrir "leituras_coleta" -> Export -> Export to CSV
--   -> abrir "alertas_todos"   -> Export -> Export to CSV
-- Salvar os dois CSV na pasta tcc2-monitoramento/resultados/ do OneDrive.
-- ---------------------------------------------------------------------
