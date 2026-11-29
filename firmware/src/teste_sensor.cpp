// Passo 1: valida a ligacao do DHT22 sem nenhuma dependencia de rede.
// Ligacao do modulo (3 pinos "+ out -", ja tem resistor de pull-up na placa):
//   +   -> 3V3
//   out -> D4 (GPIO4)
//   -   -> GND
#include <Arduino.h>
#include <DHT.h>

constexpr uint8_t PINO_DHT = 4;
DHT dht(PINO_DHT, DHT22);

uint32_t leituras = 0, falhas = 0;

void setup() {
  Serial.begin(115200);
  delay(500);
  Serial.println("\n== Teste DHT22 ==");
  dht.begin();
  delay(2000);  // o DHT22 precisa de ~2 s apos energizar
}

void loop() {
  float t = dht.readTemperature();
  float u = dht.readHumidity();
  leituras++;
  if (isnan(t) || isnan(u)) {
    falhas++;
    Serial.printf("[%lu] FALHA na leitura (falhas: %lu/%lu)\n", leituras, falhas, leituras);
  } else {
    Serial.printf("[%lu] Temperatura: %.1f C | Umidade: %.1f %% | falhas: %lu\n",
                  leituras, t, u, falhas);
  }
  delay(2500);  // intervalo minimo do DHT22 e 2 s
}
