-- =====================================================================
-- 12 - Alerta de FALHA DO SENSOR (dispositivo envia, mas sem leitura válida)
--
-- Motivo (26/10/2026): o DHT22 parou de responder às 02:15 (MT). O ESP32
-- continuou enviando um registro por minuto com 0 amostras / 12 falhas,
-- então o alerta "sem dados" (que só olha se chegou registro) não disparou
-- e as regras ignoram leituras inválidas -> mais de 6 h sem aviso.
--
-- O que muda (usa os tipos de alerta que o n8n já conhece; NÃO precisa
-- mexer no fluxo do n8n):
--   * falha do sensor  -> alerta tipo 'sem_dados', grandeza 'sensor',
--     severidade 'critica', motivo "sensor sem leituras válidas desde ...".
--     Telegram mostra "DISPOSITIVO SEM DADOS" + o motivo.
--   * sensor voltou    -> alerta tipo 'reconectado', grandeza 'sensor',
--     motivo "sensor voltou a responder após N min".
--   Critério: registros chegando, mas nenhum válido há mais de
--   regras.minutos_sem_dados (5 min). Verificado pelo mesmo pg_cron (1/min).
--
-- Não altera leituras, regras de temperatura/umidade nem o trigger
-- avaliar_regras(). Recria verificar_sem_dados() e registrar_reconexao()
-- mantendo a lógica do script 04 e acrescentando a do sensor.
-- =====================================================================

-- 1) Marcador de estado + nova grandeza 'sensor' nos alertas
alter table public.dispositivos
  add column if not exists sensor_falha boolean not null default false;

alter table public.alertas drop constraint if exists alertas_grandeza_check;
alter table public.alertas add constraint alertas_grandeza_check
  check (grandeza in ('temperatura', 'umidade', 'sensor'));

-- 2) Verificação periódica (pg_cron, a cada minuto): sem dados OU sensor em falha
create or replace function public.verificar_sem_dados()
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.regras;
  d public.dispositivos;
  v_ultima timestamptz;
  v_ultima_valida timestamptz;
  v_n int := 0;
begin
  select * into r from public.regras where id = 1;
  for d in select * from public.dispositivos where ativo for update loop
    select max(recebido_em) into v_ultima
      from public.leituras where dispositivo_id = d.id;

    -- (a) sem dados: nenhum registro há mais de N min (igual ao script 04)
    if not d.sem_dados and v_ultima is not null
       and v_ultima < now() - make_interval(mins => r.minutos_sem_dados) then
      update public.dispositivos set sem_dados = true where id = d.id;
      perform public.disparar_alerta(d, null, 'sem_dados', 'critica',
                format('sem leituras desde %s (horario de MT)',
                       to_char(v_ultima at time zone 'America/Cuiaba', 'DD/MM HH24:MI')),
                null, null);
      v_n := v_n + 1;

    -- (b) falha do sensor: registros chegando, mas nenhum válido há mais de N min
    elsif not d.sem_dados and not d.sensor_falha and v_ultima is not null
          and v_ultima >= now() - make_interval(mins => r.minutos_sem_dados) then
      select max(recebido_em) into v_ultima_valida
        from public.leituras where dispositivo_id = d.id and valido;
      if v_ultima_valida is null
         or v_ultima_valida < now() - make_interval(mins => r.minutos_sem_dados) then
        update public.dispositivos set sensor_falha = true where id = d.id;
        perform public.disparar_alerta(d, null, 'sem_dados', 'critica',
                  format('sensor sem leituras validas desde %s (horario de MT); o dispositivo continua enviando',
                         coalesce(to_char(v_ultima_valida at time zone 'America/Cuiaba', 'DD/MM HH24:MI'), '?')),
                  null, null, 'sensor');
        v_n := v_n + 1;
      end if;
    end if;
  end loop;
  return v_n;
end $$;

-- 3) A cada leitura recebida: reconexão (script 04) + sensor voltou a responder
create or replace function public.registrar_reconexao()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  d public.dispositivos;
  v_anterior timestamptz;
  v_min numeric;
begin
  select * into d from public.dispositivos where id = new.dispositivo_id for update;

  -- (a) voltou a enviar depois de "sem dados"
  if d.sem_dados then
    update public.dispositivos set sem_dados = false where id = d.id;
    select max(recebido_em) into v_anterior
      from public.leituras where dispositivo_id = d.id and id < new.id;
    v_min := round(extract(epoch from (new.recebido_em - v_anterior)) / 60);
    perform public.disparar_alerta(d, new.id, 'reconectado', 'info',
              format('voltou a enviar apos %s min sem dados (boot #%s)', v_min, new.boot_count),
              new.temperatura, new.umidade);
  end if;

  -- (b) sensor voltou a dar leitura válida
  if d.sensor_falha and new.valido then
    update public.dispositivos set sensor_falha = false where id = d.id;
    select max(recebido_em) into v_anterior
      from public.leituras where dispositivo_id = d.id and valido and id < new.id;
    v_min := round(extract(epoch from (new.recebido_em - v_anterior)) / 60);
    perform public.disparar_alerta(d, new.id, 'reconectado', 'info',
              format('sensor voltou a responder apos %s min sem leituras validas', coalesce(v_min::text, '?')),
              new.temperatura, new.umidade, 'sensor');
  end if;

  return null;
end $$;

revoke execute on function public.registrar_reconexao() from public, anon, authenticated;
revoke execute on function public.verificar_sem_dados() from public, anon, authenticated;

-- 4) Conferência
select id, nome, sem_dados, sensor_falha,
       (select max(recebido_em) at time zone 'America/Cuiaba' from public.leituras l
         where l.dispositivo_id = d.id and l.valido) as ultima_valida_mt
  from public.dispositivos d;
-- Se o sensor ainda estiver em falha, o pg_cron dispara o alerta em até 1 min.
