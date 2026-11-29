-- =====================================================================
-- 08 - Marco de inicio da coleta oficial no CPD (aplicado em 09/10/2026)
-- Inicio oficial: sexta, 09/10/2026, 11:00 (UTC-04, Cuiaba).
-- Sensor na entrada de ar frontal de um dos servidores; ESP32 preso
-- na coluna do rack; fonte de tomada ligada direto na regua (sem emenda USB).
-- Tudo antes desse instante (bancada, 1a instalacao 07:41, reposicionamento
-- ate 10:43) e ajuste e fica fora da analise.
-- =====================================================================
alter table public.dispositivos add column if not exists coleta_inicio timestamptz;
comment on column public.dispositivos.coleta_inicio is
  'Inicio da coleta oficial (instalacao final no local). Leituras/alertas anteriores sao de bancada/ajuste.';

update public.dispositivos
   set coleta_inicio = '2026-10-09 11:00:00-04', unidade = 'CPD'
 where nome = 'esp32-01';

-- Uso na analise:
--   select l.* from leituras l join dispositivos d on d.id = l.dispositivo_id
--    where l.recebido_em >= d.coleta_inicio;
