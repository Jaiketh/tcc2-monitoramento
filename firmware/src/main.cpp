// Firmware do prototipo - TCC-II (UNEMAT / Sistemas de Informacao)
// ESP32 + DHT22 -> HTTPS (REST) -> Supabase (funcao registrar_leitura)
//
// Ciclo:
//   - a cada AMOSTRA_MS (5 s) le o DHT22 e acumula a amostra na "janela";
//   - a cada INTERVALO_S (60 s) fecha a janela e gera UMA leitura com:
//       media (usada pelas regras de alerta), minima, maxima e valor
//       instantaneo (ultima amostra) de temperatura e umidade,
//       mais o numero de amostras validas e de falhas do sensor;
//   - a leitura vai para uma fila em RAM e e enviada ao backend. Se a rede
//     cair, as leituras ficam guardadas (ate BUFFER_MAX) e sao reenviadas
//     na ordem quando a conexao voltar.
//
// Telemetria enviada junto com cada leitura (metricas da Secao 3.2.5):
//   seq + boot_count -> continuidade da coleta (lacunas = leituras perdidas)
//   uptime_s         -> disponibilidade do dispositivo
//   wifi_reconnects  -> estabilidade da conexao
//   rssi             -> qualidade do sinal no local
//   amostras/falhas  -> qualidade da leitura do sensor
#include <Arduino.h>
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <Preferences.h>
#include <ArduinoJson.h>
#include <DHT.h>
#include <time.h>

#include "config.h"
#include "certificados.h"

constexpr uint8_t  PINO_DHT          = 4;                    // D4 / GPIO4
constexpr uint32_t AMOSTRA_MS        = 5000;                 // uma amostra do DHT22 a cada 5 s
constexpr size_t   BUFFER_MAX        = 180;                  // 3 h de leituras a 60 s
constexpr uint32_t INTERVALO_MS      = (uint32_t)INTERVALO_S * 1000UL;
constexpr uint8_t  AMOSTRAS_ESPERADAS = INTERVALO_MS / AMOSTRA_MS;            // 12 por minuto
constexpr uint8_t  AMOSTRAS_MINIMAS   = AMOSTRAS_ESPERADAS >= 2 ? AMOSTRAS_ESPERADAS / 2 : 1;
constexpr uint32_t WIFI_REINICIO_MS  = 15UL * 60UL * 1000UL; // reinicia se ficar 15 min sem Wi-Fi
constexpr uint8_t  ENVIOS_POR_CICLO  = 20;                   // evita travar o loop esvaziando a fila
constexpr time_t   EPOCA_VALIDA      = 1700000000;           // relogio considerado sincronizado

static_assert(INTERVALO_S >= 10, "Use INTERVALO_S >= 10 para caber varias amostras de 5 s");

struct Leitura {
  uint32_t seq;
  time_t   lidoEm;        // fim da janela; 0 = relogio ainda nao sincronizado
  float    tMed, tMin, tMax, tInst;
  float    uMed, uMin, uMax, uInst;
  uint8_t  amostras;      // amostras validas na janela
  uint8_t  falhas;        // leituras do sensor que falharam na janela
  bool     valido;        // true se amostras >= AMOSTRAS_MINIMAS
  uint32_t uptimeS;
  int8_t   rssi;
};

struct Janela {
  float   tSoma, uSoma, tMin, tMax, uMin, uMax, tUlt, uUlt;
  uint8_t n, falhas;
};

DHT dht(PINO_DHT, DHT22);
Preferences prefs;

Leitura  fila[BUFFER_MAX];
size_t   filaInicio = 0, filaTam = 0;
Janela   jan;
uint32_t bootCount = 0, proximoSeq = 1, descartadas = 0;
volatile uint32_t wifiReconexoes = 0;
volatile bool     jaConectou = false;
uint32_t ultimoWifiOkMs = 0, inicioJanelaMs = 0, ultimaAmostraMs = 0;

// ---------------------------------------------------------------- Wi-Fi
void aoObterIp(WiFiEvent_t, WiFiEventInfo_t) {
  if (jaConectou) wifiReconexoes++;
  jaConectou = true;
}

// Redes conhecidas (a 2a e opcional: defina WIFI_SSID_2/WIFI_SENHA_2 no config.h)
struct RedeWifi { const char* ssid; const char* senha; };
const RedeWifi REDES[] = {
  {WIFI_SSID, WIFI_SENHA},
#if defined(WIFI_SSID_2) && defined(WIFI_SENHA_2)
  {WIFI_SSID_2, WIFI_SENHA_2},
#endif
};
constexpr size_t QTD_REDES = sizeof(REDES) / sizeof(REDES[0]);

// Procura as redes no ar e escolhe, entre as conhecidas, a de sinal mais forte.
// Se nenhuma aparecer na busca, tenta a primeira (pode ser rede oculta).
const RedeWifi& escolherRede() {
  if (QTD_REDES == 1) return REDES[0];
  int melhor = -1, melhorRssi = -1000;
  int n = WiFi.scanNetworks();
  Serial.printf("Busca Wi-Fi: %d redes encontradas\n", n);
  for (int i = 0; i < n; i++) {
    for (size_t r = 0; r < QTD_REDES; r++) {
      if (WiFi.SSID(i) == REDES[r].ssid && WiFi.RSSI(i) > melhorRssi) {
        melhor = (int)r;
        melhorRssi = WiFi.RSSI(i);
      }
    }
  }
  WiFi.scanDelete();
  if (melhor < 0) {
    Serial.println("Nenhuma rede conhecida na busca; tentando a primeira.");
    return REDES[0];
  }
  return REDES[melhor];
}

void iniciarWifi() {
  delay(1000);                       // espera a fonte estabilizar antes de ligar o radio (evita brownout)
  WiFi.mode(WIFI_STA);
  WiFi.setTxPower(WIFI_POWER_11dBm); // potencia reduzida: elimina reinicios por subtensao (brownout)
  WiFi.setAutoReconnect(true);
  WiFi.onEvent(aoObterIp, ARDUINO_EVENT_WIFI_STA_GOT_IP);
  const RedeWifi& rede = escolherRede();
  WiFi.begin(rede.ssid, rede.senha);
  Serial.printf("Conectando a \"%s\"", rede.ssid);
  for (int i = 0; i < 40 && WiFi.status() != WL_CONNECTED; i++) {
    delay(500);
    Serial.print('.');
  }
  Serial.println(WiFi.status() == WL_CONNECTED ? " ok" : " sem conexao (seguindo com fila)");
  if (WiFi.status() == WL_CONNECTED) {
    Serial.printf("IP %s, RSSI %d dBm\n", WiFi.localIP().toString().c_str(), WiFi.RSSI());
  }
  ultimoWifiOkMs = millis();
}

void vigiarWifi() {
  if (WiFi.status() == WL_CONNECTED) {
    ultimoWifiOkMs = millis();
    return;
  }
  if (millis() - ultimoWifiOkMs > WIFI_REINICIO_MS) {
    Serial.println("Sem Wi-Fi ha 15 min: reiniciando o ESP32.");
    delay(200);
    ESP.restart();
  }
}

// ---------------------------------------------------------------- Relogio (NTP, UTC)
void iniciarRelogio() {
  configTime(0, 0, "a.st1.ntp.br", "pool.ntp.org");  // tudo em UTC; o fuso fica no banco
}

bool relogioOk() { return time(nullptr) > EPOCA_VALIDA; }

String isoUtc(time_t t) {
  struct tm tmUtc;
  gmtime_r(&t, &tmUtc);
  char buf[25];
  strftime(buf, sizeof(buf), "%Y-%m-%dT%H:%M:%SZ", &tmUtc);
  return String(buf);
}

// ---------------------------------------------------------------- Janela de amostragem
void zerarJanela() {
  jan = Janela{};
  jan.tMin = 1e9f;  jan.tMax = -1e9f;
  jan.uMin = 1e9f;  jan.uMax = -1e9f;
}

void amostrar() {
  float t = dht.readTemperature();
  float u = dht.readHumidity();
  bool plausivel = !isnan(t) && !isnan(u) && t > -40 && t < 80 && u >= 0 && u <= 100;
  if (!plausivel) {
    if (jan.falhas < 255) jan.falhas++;
    return;
  }
  jan.n++;
  jan.tSoma += t;  jan.uSoma += u;
  if (t < jan.tMin) jan.tMin = t;
  if (t > jan.tMax) jan.tMax = t;
  if (u < jan.uMin) jan.uMin = u;
  if (u > jan.uMax) jan.uMax = u;
  jan.tUlt = t;  jan.uUlt = u;
}

Leitura fecharJanela() {
  Leitura l{};
  l.seq = proximoSeq++;
  l.lidoEm = relogioOk() ? time(nullptr) : 0;
  l.uptimeS = millis() / 1000;
  l.rssi = WiFi.status() == WL_CONNECTED ? (int8_t)WiFi.RSSI() : 0;
  l.amostras = jan.n;
  l.falhas = jan.falhas;
  l.valido = jan.n >= AMOSTRAS_MINIMAS;
  if (l.valido) {
    l.tMed = jan.tSoma / jan.n;   l.uMed = jan.uSoma / jan.n;
    l.tMin = jan.tMin;            l.tMax = jan.tMax;
    l.uMin = jan.uMin;            l.uMax = jan.uMax;
    l.tInst = jan.tUlt;           l.uInst = jan.uUlt;
  }
  zerarJanela();
  return l;
}

// ---------------------------------------------------------------- Fila em RAM
void enfileirar(const Leitura& l) {
  if (filaTam == BUFFER_MAX) {  // cheia: descarta a mais antiga
    filaInicio = (filaInicio + 1) % BUFFER_MAX;
    filaTam--;
    descartadas++;
  }
  fila[(filaInicio + filaTam) % BUFFER_MAX] = l;
  filaTam++;
}

// ---------------------------------------------------------------- Envio HTTPS
// Retorna true se o backend aceitou (ou se a leitura ja existia: HTTP 409).
bool enviar(const Leitura& l) {
  JsonDocument doc;
  doc["p_token"] = DEVICE_TOKEN;
  doc["p_seq"] = l.seq;
  doc["p_boot_count"] = bootCount;
  if (l.lidoEm) doc["p_lido_em"] = isoUtc(l.lidoEm); else doc["p_lido_em"] = nullptr;
  doc["p_valido"] = l.valido;
  if (l.valido) {
    doc["p_temperatura"] = serialized(String(l.tMed, 1));
    doc["p_umidade"]     = serialized(String(l.uMed, 1));
    doc["p_temp_min"]    = serialized(String(l.tMin, 1));
    doc["p_temp_max"]    = serialized(String(l.tMax, 1));
    doc["p_temp_inst"]   = serialized(String(l.tInst, 1));
    doc["p_umid_min"]    = serialized(String(l.uMin, 1));
    doc["p_umid_max"]    = serialized(String(l.uMax, 1));
    doc["p_umid_inst"]   = serialized(String(l.uInst, 1));
  } else {
    doc["p_temperatura"] = nullptr;
    doc["p_umidade"] = nullptr;
  }
  doc["p_amostras"] = l.amostras;
  doc["p_falhas"] = l.falhas;
  doc["p_uptime_s"] = l.uptimeS;
  doc["p_wifi_reconnects"] = (uint32_t)wifiReconexoes;
  doc["p_rssi"] = l.rssi;
  String corpo;
  serializeJson(doc, corpo);

  WiFiClientSecure cliente;
  cliente.setCACert(ROOT_CA_BUNDLE);  // valida o certificado do servidor (sem setInsecure)
  HTTPClient http;
  http.setTimeout(10000);
  if (!http.begin(cliente, String(SUPABASE_URL) + "/rest/v1/rpc/registrar_leitura")) {
    Serial.println("Falha ao iniciar HTTP");
    return false;
  }
  http.addHeader("Content-Type", "application/json");
  http.addHeader("apikey", SUPABASE_KEY);
  // Chaves antigas (JWT "eyJ...") tambem vao no Authorization; as novas (sb_publishable_) nao.
  if (strncmp(SUPABASE_KEY, "eyJ", 3) == 0) {
    http.addHeader("Authorization", String("Bearer ") + SUPABASE_KEY);
  }

  int codigo = http.POST(corpo);
  bool ok = (codigo >= 200 && codigo < 300) || codigo == 409;
  if (!ok) {
    Serial.printf("Envio falhou (HTTP %d): %s\n", codigo,
                  codigo > 0 ? http.getString().c_str() : http.errorToString(codigo).c_str());
  }
  http.end();
  return ok;
}

void esvaziarFila() {
  for (uint8_t n = 0; n < ENVIOS_POR_CICLO && filaTam > 0; n++) {
    if (WiFi.status() != WL_CONNECTED) return;
    if (!enviar(fila[filaInicio])) return;  // tenta de novo no proximo ciclo, na mesma ordem
    filaInicio = (filaInicio + 1) % BUFFER_MAX;
    filaTam--;
  }
}

// ---------------------------------------------------------------- Arduino
void setup() {
  Serial.begin(115200);
  delay(300);

  prefs.begin("tcc2", false);
  bootCount = prefs.getUInt("boot", 0) + 1;
  prefs.putUInt("boot", bootCount);
  prefs.end();
  Serial.printf("\n== Monitor CPD | boot #%lu | %u amostras/min ==\n", bootCount, AMOSTRAS_ESPERADAS);

  dht.begin();
  iniciarWifi();
  iniciarRelogio();
  delay(2000);  // estabiliza o DHT22

  zerarJanela();
  inicioJanelaMs = millis();
  ultimaAmostraMs = millis() - AMOSTRA_MS;  // primeira amostra ja no primeiro loop
}

void loop() {
  vigiarWifi();

  if (millis() - ultimaAmostraMs >= AMOSTRA_MS) {
    ultimaAmostraMs = millis();
    amostrar();
  }

  if (millis() - inicioJanelaMs >= INTERVALO_MS) {
    inicioJanelaMs += INTERVALO_MS;  // mantem as janelas alinhadas, sem acumular atraso
    Leitura l = fecharJanela();
    enfileirar(l);
    if (l.valido) {
      Serial.printf("#%lu T %.1f (%.1f-%.1f) C | U %.1f (%.1f-%.1f) %% | %u amostras, %u falhas | fila %u | relogio %s\n",
                    l.seq, l.tMed, l.tMin, l.tMax, l.uMed, l.uMin, l.uMax,
                    l.amostras, l.falhas, (unsigned)filaTam, relogioOk() ? "ok" : "sem NTP");
    } else {
      Serial.printf("#%lu leitura invalida (%u amostras, %u falhas) | fila %u\n",
                    l.seq, l.amostras, l.falhas, (unsigned)filaTam);
    }
  }

  esvaziarFila();
  delay(20);
}
