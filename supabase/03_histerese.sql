-- =====================================================================
-- 03 - Histerese na normalizacao dos alertas
-- Problema observado em 03/10/2026: com a umidade oscilando em torno de 70%,
-- a regra alternava desvio/normalizado a cada poucos minutos ("flapping").
-- Solucao: para voltar ao estado normal, as ultimas N leituras precisam estar
-- dentro da faixa COM FOLGA (ex.: umidade <= 67% em vez de <= 70%).
-- O disparo do alerta continua nos limites normativos (ASHRAE).
-- =====================================================================

alter table public.regras
  add column if not exists histerese_temp numeric(4,1) not null default 1.0,
  add column if not exists histerese_umid numeric(4,1) not null default 3.0;

-- true se a leitura esta dentro da faixa com a folga da histerese
create or replace function public.dentro_com_folga(t numeric, u numeric, r public.regras)
returns boolean language sql immutable as $$
  select t >= r.temp_min + r.histerese_temp
     and t <= r.temp_max - r.histerese_temp
     and u <= r.umid_max - r.histerese_umid
     and (r.umid_min is null or u >= r.umid_min + r.histerese_umid)
$$;

create or replace function public.avaliar_regras()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.regras;
  d public.dispositivos;
  v_qtd int;
  v_todas_fora boolean;
  v_todas_folga boolean;
  v_motivo text;
begin
  if not new.valido then
    return null;
  end if;

  select * into r from public.regras where id = 1;
  select * into d from public.dispositivos where id = new.dispositivo_id for update;

  select count(*),
         bool_and(public.motivo_desvio(x.temperatura, x.umidade, r) is not null),
         bool_and(public.dentro_com_folga(x.temperatura, x.umidade, r))
    into v_qtd, v_todas_fora, v_todas_folga
    from (select temperatura, umidade
            from public.leituras
           where dispositivo_id = new.dispositivo_id and valido
           order by id desc
           limit r.leituras_consecutivas) x;

  if v_qtd < r.leituras_consecutivas then
    return null;
  end if;

  v_motivo := public.motivo_desvio(new.temperatura, new.umidade, r);

  if d.estado = 'normal' and v_todas_fora then
    update public.dispositivos set estado = 'alerta' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'desvio',
              public.severidade_desvio(new.temperatura, new.umidade, r),
              v_motivo, new.temperatura, new.umidade);
  elsif d.estado = 'alerta' and v_todas_folga then
    update public.dispositivos set estado = 'normal' where id = d.id;
    perform public.disparar_alerta(d, new.id, 'normalizado', 'info',
              format('condicoes voltaram para a faixa recomendada (com folga de %s °C / %s p.p.)',
                     r.histerese_temp, r.histerese_umid),
              new.temperatura, new.umidade);
  end if;

  return null;
end $$;
