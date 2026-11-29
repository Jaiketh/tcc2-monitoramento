// Copie este arquivo para "config.h" e preencha. O config.h NAO vai para o Git.
#pragma once

// Wi-Fi (2,4 GHz; o ESP32 nao conecta em 5 GHz)
#define WIFI_SSID      "nome-da-rede"
#define WIFI_SENHA     "senha-da-rede"

// Supabase: Project Settings > API
#define SUPABASE_URL   "https://SEU-PROJETO.supabase.co"
#define SUPABASE_KEY   "sb_publishable_..."   // chave publica (publishable ou anon). Nunca a service_role/secret.

// Token do dispositivo, gerado por: select cadastrar_dispositivo('esp32-01', 'Bancada');
#define DEVICE_TOKEN   "cole-aqui-o-token-gerado"

// Intervalo entre leituras, em segundos (minimo 3)
#define INTERVALO_S    60
