-- =====================================================================
-- 04 - Alerta de "sem dados" (pg_cron) + aviso de "voltou a enviar"
--
-- Sem dados : a cada 1 min, o pg_cron roda verificar_sem_dados(). Dispositivo
--             ativo ha mais de N min (regras.minutos_sem_dados) sem leitura
--             -> alerta "sem_dados" (critica) e marca dispositivos.sem_dados.
-- Reconexao : a primeira leitura que chegar de um dispositivo marcado como
--             sem_dados -> alerta "reconectado" (info), com o tempo sem dados.
-- =====================================================================

-- 1) Novo tipo de alerta e marcador de estado no dispositivo
alter table public.alertas drop constraint if exists alertas_tipo_check;
alter table public.alertas add constraint alertas_tipo_check
  check (tipo in ('desvio', 'normalizado', 'sem_dados', 'reconectado'));

alter table public.dispositivos
  add column if not exists sem_dados boolean not null default false;

-- 2) Verificacao periodica (chamada pelo pg_cron)
create or replace function public.verificar_sem_dados()
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.regras;
  d public.dispositivos;
  v_ultima timestamptz;
  v_n int := 0;
begin
  select * into r from public.regras where id = 1;
  for d in select * from public.dispositivos where ativo and not sem_dados for update loop
    select max(recebido_em) into v_ultima from public.leituras where dispositivo_id = d.id;
    if v_ultima is not null and v_ultima < now() - make_interval(mins => r.minutos_sem_dados) then
      update public.dispositivos set sem_dados = true where id = d.id;
      perform public.disparar_alerta(d, null, 'sem_dados', 'critica',
                format('sem leituras desde %s (horario de MT)',
                       to_char(v_ultima at time zone 'America/Cuiaba', 'DD/MM HH24:MI')),
                null, null);
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end $$;

-- 3) Aviso de reconexao: roda a cada leitura recebida (valida ou nao)
create or replace function public.registrar_reconexao()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  d public.dispositivos;
  v_anterior timestamptz;
  v_min numeric;
begin
  select * into d from public.dispositivos where id = new.dispositivo_id for update;
  if not d.sem_dados then
    return null;
  end if;

  update public.dispositivos set sem_dados = false where id = d.id;
  select max(recebido_em) into v_anterior
    from public.leituras where dispositivo_id = d.id and id < new.id;
  v_min := round(extract(epoch from (new.recebido_em - v_anterior)) / 60);

  perform public.disparar_alerta(d, new.id, 'reconectado', 'info',
            format('voltou a enviar apos %s min sem dados (boot #%s)', v_min, new.boot_count),
            new.temperatura, new.umidade);
  return null;
end $$;

drop trigger if exists trg_reconexao on public.leituras;
create trigger trg_reconexao
  after insert on public.leituras
  for each row execute function public.registrar_reconexao();

revoke execute on function public.registrar_reconexao() from public, anon, authenticated;
revoke execute on function public.verificar_sem_dados() from public, anon, authenticated;

-- 4) Agendamento no pg_cron: a cada minuto (recria se ja existir)
create extension if not exists pg_cron;
select cron.unschedule(jobid) from cron.job where jobname = 'verificar-sem-dados';
select cron.schedule('verificar-sem-dados', '* * * * *', $$select public.verificar_sem_dados()$$);
