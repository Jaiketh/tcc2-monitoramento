-- Rodar no SQL Editor DEPOIS do 01_esquema.sql, um bloco por vez.

-- 1) Cadastrar o ESP32. O resultado e o token: copie para DEVICE_TOKEN no config.h.
--    Ele nao e guardado no banco (so o hash) e nao pode ser recuperado depois.
select public.cadastrar_dispositivo('esp32-01', 'Bancada');

-- 2) Quando o n8n estiver no ar: URL do webhook e um segredo compartilhado.
--    Gere o segredo com:  select replace(gen_random_uuid()::text, '-', '');
update public.regras
   set webhook_url    = 'https://SEU-N8N/webhook/alerta-cpd',
       webhook_secret = 'COLE-O-SEGREDO-AQUI'
 where id = 1;

-- 3) Verificacao de dispositivo sem dados, a cada minuto (pg_cron).
--    No painel: Database > Extensions > habilite "pg_cron" (ou rode a linha abaixo).
create extension if not exists pg_cron;
select cron.schedule('verificar-sem-dados', '* * * * *', $$select public.verificar_sem_dados()$$);

-- ---------------------------------------------------------------- Consultas uteis
-- Ultimas leituras
select id, recebido_em at time zone 'America/Cuiaba' as recebido, temperatura, umidade,
       valido, seq, boot_count, wifi_reconnects, rssi
  from public.leituras order by id desc limit 20;

-- Alertas e latencia (deteccao -> confirmacao do Telegram)
select id, tipo, severidade, motivo, status,
       detectado_em at time zone 'America/Cuiaba' as detectado,
       extract(epoch from (enviado_em - detectado_em)) as latencia_s
  from public.alertas order by id desc limit 20;

-- Resposta HTTP das chamadas ao webhook (diagnostico do pg_net)
select id, status_code, error_msg, created from net._http_response order by id desc limit 10;

-- Teste da regra SEM esquentar o sensor: baixe o limite temporariamente...
-- update public.regras set temp_max = 20 where id = 1;
-- ...e depois volte ao valor normativo:
-- update public.regras set temp_max = 27 where id = 1;
