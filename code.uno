#include <WiFi.h>
#include <Firebase_ESP_Client.h>
#include "addons/TokenHelper.h"
#include "addons/RTDBHelper.h"
#include <OneWire.h>
#include <DallasTemperature.h>

// ===== KONFIGURASI (ISI SENDIRI, JANGAN BAGIKAN KE PUBLIK) =====
#define WIFI_SSID       "NAMA-WIFI"
#define WIFI_PASSWORD   "PASSWORD-WIFI"
#define API_KEY         "API KEY DATABASE"
#define DATABASE_URL    "LINK DATABASE FIREBASE"

#define USER_EMAIL      "EMAIL FIREBASE YANG DIGUNAKAN"
#define USER_PASSWORD   "PASSWORD USER FIREBASE"

// Pin Sensor
#define PIN_SUHU        4    // DS18B20 - pin digital
#define PIN_SALINITAS   35   // ADC pin untuk sensor salinitas

// Interval kirim: 2 menit = 120000 ms
#define INTERVAL_MS     120000

// ===== KALIBRASI SALINITAS (WAJIB DIISI DARI HASIL PENGUKURAN ANDA) =====
// Titik 1: probe di air tawar/aquades
#define V_KAL_0         0.10    // tegangan (V) yang terbaca di Serial Monitor
#define S_KAL_0         0.0     // salinitas sebenarnya (ppt)
// Titik 2: probe di larutan standar / air yang sudah diukur refraktometer
#define V_KAL_1         2.20    // tegangan (V) yang terbaca di Serial Monitor
#define S_KAL_1         35.0    // salinitas sebenarnya (ppt)

// Kompensasi suhu (koefisien umum konduktivitas air ~2% per derajat C)
#define KOEF_SUHU       0.02
#define SUHU_REFERENSI  25.0

// ===== OBJEK DS18B20 =====
OneWire oneWire(PIN_SUHU);
DallasTemperature sensors(&oneWire);

// ===== OBJEK FIREBASE =====
FirebaseData fbdo;
FirebaseAuth auth;
FirebaseConfig config;

// ===== VARIABEL =====
unsigned long lastSendTime = 0;
bool signupOK = false;

// ===== FUNGSI BACA SENSOR =====

float bacaSuhu() {
  sensors.requestTemperatures();
  float suhu = sensors.getTempCByIndex(0);
  if (suhu == DEVICE_DISCONNECTED_C) {
    Serial.println("ERROR: Sensor DS18B20 tidak terbaca!");
    return -999.0;
  }
  return suhu;
}

// suhu = -999.0 berarti sensor suhu error -> kompensasi suhu dilewati
float bacaSalinitas(float suhu) {
  // Rata-rata 20 kali pembacaan untuk meredam noise ADC
  uint32_t totalMv = 0;
  for (int i = 0; i < 20; i++) {
    totalMv += analogReadMilliVolts(PIN_SALINITAS);  // sudah terkalibrasi bawaan ESP32
    delay(5);
  }
  float voltage = (totalMv / 20.0) / 1000.0;
  float voltageAsli = voltage;

  // Kompensasi suhu (jika sensor suhu valid)
  if (suhu > -100.0) {
    voltage = voltage / (1.0 + KOEF_SUHU * (suhu - SUHU_REFERENSI));
  }

  // Konversi linear dua titik (tanpa batas atas buatan)
  float salinitas = S_KAL_0 + (voltage - V_KAL_0) * (S_KAL_1 - S_KAL_0) / (V_KAL_1 - V_KAL_0);
  if (salinitas < 0) salinitas = 0;

  Serial.printf("Salinitas -> V mentah: %.3f | V kompensasi: %.3f | ppt: %.2f\n",
                voltageAsli, voltage, salinitas);

  if (voltageAsli > 3.05) {
    Serial.println("PERINGATAN: tegangan mendekati batas ADC, pembacaan bisa jenuh!");
  }

  return salinitas;
}

// ===== FUNGSI CEK KONEKSI WIFI (RECONNECT JIKA PUTUS) =====
bool pastikanWiFi() {
  if (WiFi.status() == WL_CONNECTED) return true;

  Serial.println("WiFi putus, mencoba reconnect...");
  WiFi.disconnect();
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);

  int retry = 0;
  while (WiFi.status() != WL_CONNECTED && retry < 20) {
    delay(500);
    Serial.print(".");
    retry++;
  }
  Serial.println();

  if (WiFi.status() == WL_CONNECTED) {
    Serial.println("WiFi reconnect berhasil: " + WiFi.localIP().toString());
    return true;
  } else {
    Serial.println("WiFi reconnect GAGAL");
    return false;
  }
}

// ===== FUNGSI SINKRONISASI NTP DENGAN TIMEOUT =====
bool syncNTP() {
  configTime(25200, 0, "pool.ntp.org", "time.nist.gov", "id.pool.ntp.org");
  Serial.print("Sinkronisasi waktu NTP");

  struct tm timeinfo;
  int retry = 0;
  while (!getLocalTime(&timeinfo, 5000) && retry < 10) {
    Serial.print(".");
    retry++;
  }
  Serial.println();

  if (getLocalTime(&timeinfo) && timeinfo.tm_year > (2020 - 1900)) {
    Serial.println(&timeinfo, "Waktu tersinkron: %Y-%m-%d %H:%M:%S");
    return true;
  } else {
    Serial.println("NTP GAGAL sinkron (waktu tidak valid)");
    return false;
  }
}

// ===== SETUP =====
void setup() {
  Serial.begin(115200);
  delay(1000);

  // Atur atenuasi ADC agar rentang baca ~0-3.1 V
  analogSetPinAttenuation(PIN_SALINITAS, ADC_11db);
  analogReadResolution(12);

  // 1. Init sensor DS18B20
  sensors.begin();
  Serial.println("DS18B20 diinisialisasi");

  // 2. Koneksi WiFi
  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  Serial.print("Menghubungkan ke WiFi");
  int wifiRetry = 0;
  while (WiFi.status() != WL_CONNECTED && wifiRetry < 40) {
    delay(500);
    Serial.print(".");
    wifiRetry++;
  }

  if (WiFi.status() == WL_CONNECTED) {
    Serial.println("\nWiFi terhubung: " + WiFi.localIP().toString());
    Serial.println("RSSI: " + String(WiFi.RSSI()) + " dBm");
  } else {
    Serial.println("\nWiFi GAGAL terhubung, restart ESP32...");
    delay(3000);
    ESP.restart();
  }

  // 3. Sinkronisasi waktu NTP (wajib untuk SSL)
  int ntpRetry = 0;
  while (!syncNTP() && ntpRetry < 5) {
    ntpRetry++;
    delay(2000);
  }

  // 4. Konfigurasi Firebase
  config.api_key = API_KEY;
  config.database_url = DATABASE_URL;
  config.token_status_callback = tokenStatusCallback;

  auth.user.email    = USER_EMAIL;
  auth.user.password = USER_PASSWORD;
  signupOK = true;

  // Kurangi buffer SSL untuk hemat RAM (membantu stabilitas SSL)
  fbdo.setBSSLBufferSize(2048, 512);
  fbdo.setResponseSize(2048);

  Firebase.begin(&config, &auth);
  Firebase.reconnectWiFi(true);
  Firebase.setDoubleDigits(5);

  // Beri waktu untuk token terbit sebelum loop berjalan
  Serial.println("Menunggu Firebase token...");
  unsigned long tokenWait = millis();
  while (auth.token.uid == "" && millis() - tokenWait < 15000) {
    delay(200);
  }

  Serial.print("Free heap setelah init: ");
  Serial.println(ESP.getFreeHeap());

  Serial.println("Setup selesai, mulai loop...");
}

// ===== LOOP =====
void loop() {

  // Cek koneksi WiFi
  if (!pastikanWiFi()) {
    delay(3000);
    return;
  }

  // Tunggu Firebase siap
  if (!Firebase.ready()) {
    Serial.println("Menunggu Firebase ready...");
    delay(1000);
    return;
  }

  unsigned long now = millis();

  // Kirim setiap 2 menit
  if (signupOK && (now - lastSendTime >= INTERVAL_MS || lastSendTime == 0)) {
    lastSendTime = now;

    float suhu      = bacaSuhu();
    float salinitas = bacaSalinitas(suhu);

    // Ambil timestamp dari NTP
    struct tm timeinfo;
    char timestamp[30];
    if (getLocalTime(&timeinfo)) {
      strftime(timestamp, sizeof(timestamp), "%Y-%m-%d_%H:%M:%S", &timeinfo);
    } else {
      sprintf(timestamp, "%lu", now / 1000);
    }

    Serial.printf("Suhu: %.2f C | Salinitas: %.2f PPT | Waktu: %s\n", suhu, salinitas, timestamp);
    Serial.println("RSSI: " + String(WiFi.RSSI()) + " dBm | Free heap: " + String(ESP.getFreeHeap()));

    // Jangan kirim kalau sensor error
    if (suhu == -999.0) {
      Serial.println("Skip kirim — sensor suhu bermasalah");
      return;
    }

    // Susun JSON
    FirebaseJson json;
    json.set("temperature", suhu);
    json.set("salinity", salinitas);
    json.set("timestamp", String(timestamp));

    // Retry hingga 3x jika SSL/koneksi gagal
    bool sukses = false;
    for (int attempt = 1; attempt <= 3 && !sukses; attempt++) {
      if (Firebase.RTDB.setJSON(&fbdo, "/sensor", &json)) {
        Serial.println("Data terkirim & tertimpa (attempt " + String(attempt) + ")");
        sukses = true;
      } else {
        Serial.println("Gagal kirim (attempt " + String(attempt) + "): " + fbdo.errorReason());
        delay(2000);
      }
    }

    if (!sukses) {
      Serial.println("Pengiriman gagal setelah 3x percobaan, lanjut ke siklus berikutnya.");
    }
  }
}


