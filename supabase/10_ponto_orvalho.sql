-- =====================================================================
-- 10 - Regra de umidade pelo ponto de orvalho (ASHRAE TC 9.9, 5a ed.)
-- Motivo (parecer do orientador, 14/10/2026): a faixa recomendada da ASHRAE
-- limita a umidade pelo ponto de orvalho (-9 a 15 °C) E por UR <= 70%.
-- Acima de ~21 °C o ponto de orvalho de 15 °C e o limite mais restritivo;
-- a regra anterior (so UR > 70%) nao detectava esse caso.
--
-- O que muda:
--   a) funcao ponto_orvalho(t, u) - aproximacao de Magnus (Alduchov e
--      Eskridge, 1996: a = 17.625, b = 243.04 °C);
--   b) coluna gerada leituras.ponto_orvalho (preenche tambem o historico);
--   c) novos parametros em "regras";
--   d) regras de umidade passam a considerar UR e ponto de orvalho;
--   e) avaliar_regras() recriado chamando as novas funcoes.
--
-- ANTES DE EXECUTAR: conferir se a versao atual de avaliar_regras() e a do
-- script 06 (o 07, 08 e 09 nao deveriam ter alterado o trigger):
--   select pg_get_functiondef('public.avaliar_regras'::regproc);
-- Se houver diferencas, NAO execute; me envie o resultado.
--
-- DEPOIS DE EXECUTAR: anotar data/hora (fuso MT) - entra no texto do artigo.
-- =====================================================================

-- ---------------------------------------------------------------- a) funcao
create or replace function public.ponto_orvalho(t numeric, u numeric)
returns numeric language sql immutable as $$
  select case
    when t is null or u is null or u <= 0 then null
    else round((243.04 * (ln(u / 100.0) + 17.625 * t / (243.04 + t))
               / (17.625 - (ln(u / 100.0) + 17.625 * t / (243.04 + t))))::numeric, 1)
  end
$$;

-- ---------------------------------------------------------------- b) coluna gerada
alter table public.leituras
  add column if not exists ponto_orvalho numeric(4,1)
  generated always as (public.ponto_orvalho(temperatura, umidade)) stored;

comment on column public.leituras.ponto_orvalho is
  'Ponto de orvalho (°C) calculado da media do minuto (Magnus; Alduchov e Eskridge, 1996)';

-- ---------------------------------------------------------------- c) parametros
alter table public.regras
  add column if not exists po_min           numeric(4,1) not null default -9.0,  -- recomendada
  add column if not exists po_max           numeric(4,1) not null default 15.0,  -- recomendada
  add column if not exists po_critico       numeric(4,1) not null default 17.0,  -- admissivel A1
  add column if not exists umid_critica_min numeric(4,1) not null default 8.0,   -- admissivel A1
  add column if not exists histerese_po     numeric(4,1) not null default 1.0;

-- ---------------------------------------------------------------- d) regras de umidade
create or replace function public.motivo_umid_po(t numeric, u numeric, r public.regras)
returns text language sql immutable as $$
  select nullif(concat_ws('; ',
    case when u > r.umid_max
         then format('umidade %s%% acima de %s%%', u, r.umid_max) end,
    case when r.umid_min is not null and u < r.umid_min
         then format('umidade %s%% abaixo de %s%%', u, r.umid_min) end,
    case when public.ponto_orvalho(t, u) > r.po_max
         then format('ponto de orvalho %s °C acima de %s °C', public.ponto_orvalho(t, u), r.po_max) end,
    case when public.ponto_orvalho(t, u) < r.po_min
         then format('ponto de orvalho %s °C abaixo de %s °C', public.ponto_orvalho(t, u), r.po_min) end
  ), '')
$$;

create or replace function public.severidade_umid_po(t numeric, u numeric, r public.regras)
returns text language sql immutable as $$
  select case
    when u > r.umid_max + r.margem_critica_umid          -- UR > 80%
      or u < r.umid_critica_min                          -- UR < 8%
      or public.ponto_orvalho(t, u) > r.po_critico       -- PO > 17 °C
    then 'critica' else 'atencao' end
$$;

create or replace function public.umid_po_com_folga(t numeric, u numeric, r public.regras)
returns boolean language sql immutable as $$
  select u <= r.umid_max - r.histerese_umid
     and (r.umid_min is null or u >= r.umid_min + r.histerese_umid)
     and public.ponto_orvalho(t, u) <= r.po_max - r.histerese_po
     and public.ponto_orvalho(t, u) >= r.po_min + r.histerese_po
$$;

-- ---------------------------------------------------------------- e) trigger
-- Igual ao do script 06, trocando apenas as funcoes de umidade.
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
         bool_and(public.motivo_umid_po(x.temperatura, x.umidade, r) is not null),
         bool_and(public.umid_po_com_folga(x.temperatura, x.umidade, r))
    into v_qtd, v_t_fora, v_t_folga, v_u_fora, v_u_folga
    from (select temperatura, umidade
            from public.leituras
           where dispositivo_id = new.dispositivo_id and valido
           order by id desc
           limit r.leituras_consecutivas) x;

  if v_qtd < r.leituras_consecutivas then
    return null;
  end if;

  -- Temperatura (sem alteracao)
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

  -- Umidade: UR e ponto de orvalho
  if d.estado_umid = 'normal' and v_u_fora then
    update public.dispositivos set estado_umid = 'alerta' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'desvio',
              public.severidade_umid_po(new.temperatura, new.umidade, r),
              public.motivo_umid_po(new.temperatura, new.umidade, r),
              new.temperatura, new.umidade, 'umidade');
  elsif d.estado_umid = 'alerta' and v_u_folga then
    update public.dispositivos set estado_umid = 'normal' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'normalizado', 'info',
              format('umidade voltou para a faixa recomendada (UR ate %s%%, ponto de orvalho %s a %s °C, com folga)',
                     r.umid_max - r.histerese_umid, r.po_min + r.histerese_po, r.po_max - r.histerese_po),
              new.temperatura, new.umidade, 'umidade');
  end if;

  return null;
end $$;

revoke execute on function public.motivo_umid_po(numeric, numeric, public.regras)    from public, anon, authenticated;
revoke execute on function public.severidade_umid_po(numeric, numeric, public.regras) from public, anon, authenticated;
revoke execute on function public.umid_po_com_folga(numeric, numeric, public.regras)  from public, anon, authenticated;

-- ---------------------------------------------------------------- verificacao
-- 1) Ponto de orvalho das ultimas leituras:
--   select recebido_em at time zone 'America/Cuiaba' as hora_mt, temperatura, umidade, ponto_orvalho
--     from public.leituras where valido order by id desc limit 10;
-- 2) Quantos minutos da coleta oficial ficaram acima de 15 °C de ponto de orvalho:
--   select count(*) filter (where l.ponto_orvalho > 15) as min_acima_15, count(*) as total
--     from public.leituras l join public.dispositivos d on d.id = l.dispositivo_id
--    where l.valido and l.recebido_em >= d.coleta_inicio;
-- Obs.: se o ponto de orvalho atual ja estiver acima de 15 °C, o proximo
-- ciclo de 3 leituras vai gerar um alerta de umidade - comportamento esperado.
