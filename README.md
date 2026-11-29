# tcc2-monitoramento

Código do Trabalho de Conclusão de Curso **"Sistema de Monitoramento Baseado em IoT e Automação para Pequenos Centros de Dados"** (Bacharelado em Sistemas de Informação, UNEMAT, Campus de Sinop).

Autor: Thiago Smerdeck Pereira. Orientador: Prof. Dr. Benevid Felix da Silva.

Um ESP32 com sensor DHT22 envia uma leitura por minuto ao Supabase (PostgreSQL). Um gatilho no banco avalia as regras de alerta, com persistência de três leituras, histerese e ponto de orvalho. Quando o estado muda, o banco chama o n8n, que avisa a equipe de TI pelo Telegram e confirma o envio no banco. O Zabbix pode ler o estado atual com um token somente leitura.

```
ESP32 + DHT22 --HTTPS/JSON--> Supabase (rpc registrar_leitura)
                                 └─ trigger: desvio em 3 leituras seguidas?
                                      └─ pg_net --> n8n (webhook) --> Telegram
                                                      └─ rpc confirmar_alerta (horário de envio)
pg_cron (1 min) --> verificar_sem_dados() --> alerta se o ESP32 parar de enviar
                                              ou se o sensor parar de responder
```

## Estrutura

| Pasta | Conteúdo |
| --- | --- |
| `firmware/` | Projeto PlatformIO: `teste_sensor` (só serial) e `monitor` (completo) |
| `supabase/` | Scripts SQL na ordem em que foram aplicados (01 a 12) |
| `n8n/` | Fluxos exportados: alerta no Telegram e comando `/status` |
| `zabbix/` | Template do Zabbix 7.4 que lê o estado pelo Supabase |

## Ligação do sensor (módulo DHT22 de 3 terminais)

| Módulo | ESP32 DevKit V1 |
| --- | --- |
| `+` | `3V3` |
| `out` | `GPIO4` |
| `-` | `GND` |

O módulo já tem o resistor de pull-up. Use 3V3, não 5 V.

## Como montar

1. **Banco:** no SQL Editor do Supabase, execute os scripts de `supabase/` em ordem, de `01` a `12`. O bloco 1 do `02_configuracao.sql` cadastra o dispositivo e mostra o token **uma única vez**.
2. **Firmware:** copie `firmware/include/config.example.h` para `config.h` e preencha a rede Wi-Fi (2,4 GHz), a URL do projeto, a chave **publishable** e o token. No PlatformIO, use o ambiente `teste_sensor` para validar a ligação e depois o `monitor`.
3. **n8n:** importe os dois fluxos de `n8n/`, crie as credenciais (bot do Telegram e cabeçalho com a chave de serviço do Supabase) e troque `SEU_CHAT_ID` e `SEU-PROJETO` pelos seus valores. Depois, informe a URL do webhook e um segredo compartilhado no bloco 2 do `02_configuracao.sql`.
4. **Zabbix (opcional):** importe o template de `zabbix/`, preencha as macros `{$SUPABASE_URL}`, `{$SUPABASE_KEY}` e `{$TOKEN_LEITURA}` (gerado com `select public.criar_token_leitura('zabbix');`).

## Segurança

- O ESP32 guarda só a chave **pública** (publishable/anon), que só consegue chamar `registrar_leitura`. As tabelas ficam bloqueadas para a API pública.
- Cada dispositivo tem um token próprio; o banco guarda apenas o hash SHA-256.
- O TLS é validado com certificados raiz públicos embarcados (`firmware/include/certificados.h`), sem `setInsecure()`.
- `config.h` está no `.gitignore`. Nenhuma senha, chave ou token real faz parte deste repositório.
