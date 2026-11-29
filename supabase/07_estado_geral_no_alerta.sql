-- =====================================================================
-- 07 - Estado geral no payload do alerta (09/10/2026)
-- O webhook passa a enviar o estado ATUAL das duas grandezas (lido depois
-- da mudanca de estado). Assim o n8n diferencia:
--   - "UMIDADE NORMALIZADA, mas a temperatura continua em alerta" (atualizacao)
--   - "CONDICOES NORMALIZADAS" (as duas grandezas normais)
-- Mesma assinatura da versao 06: apenas o corpo muda.
-- =====================================================================

create or replace function public.disparar_alerta(
  p_disp public.dispositivos, p_leitura_id bigint, p_tipo text, p_severidade text,
  p_motivo text, p_t numeric, p_u numeric, p_grandeza text default null)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.regras;
  v_id bigint;
  v_detectado timestamptz;
  v_req bigint;
  v_estado_temp text;
  v_estado_umid text;
begin
  select * into r from public.regras where id = 1;
  -- estado atual (o trigger ja atualizou a grandeza que mudou)
  select estado_temp, estado_umid into v_estado_temp, v_estado_umid
    from public.dispositivos where id = p_disp.id;

  insert into public.alertas (dispositivo_id, leitura_id, tipo, severidade, motivo, temperatura, umidade, grandeza)
  values (p_disp.id, p_leitura_id, p_tipo, p_severidade, p_motivo, p_t, p_u, p_grandeza)
  returning id, detectado_em into v_id, v_detectado;

  if r.webhook_url is not null then
    select net.http_post(
      url     := r.webhook_url,
      body    := jsonb_build_object(
                   'alerta_id', v_id, 'tipo', p_tipo, 'grandeza', p_grandeza, 'severidade', p_severidade,
                   'motivo', p_motivo, 'dispositivo', p_disp.nome, 'unidade', p_disp.unidade,
                   'temperatura', p_t, 'umidade', p_u, 'detectado_em', v_detectado,
                   'estado_temp', v_estado_temp, 'estado_umid', v_estado_umid),
      headers := jsonb_build_object('Content-Type', 'application/json',
                                    'x-webhook-secret', coalesce(r.webhook_secret, ''))
    ) into v_req;
    update public.alertas set net_request_id = v_req where id = v_id;
  end if;
  return v_id;
end $$;
revoke execute on function public.disparar_alerta(public.dispositivos, bigint, text, text, text, numeric, numeric, text)
  from public, anon, authenticated;
