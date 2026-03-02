
#include <Arduino.h>
#include <SPI.h>
#include <RadioLib.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>

/* ===== SX1262 Pins (Heltec V3 style) ===== */
#define LORA_SCK   9
#define LORA_MISO  11
#define LORA_MOSI  10
#define LORA_NSS   8
#define LORA_RST   12
#define LORA_BUSY  13
#define LORA_DIO1  14

/* ===== BLE UUIDs ===== */
#define SERVICE_UUID "12345678-1234-1234-1234-1234567890ab"
#define CHAR_UUID    "abcd1234-5678-1234-5678-abcdef123456"

/* ===== Region ===== */
#define LORA_FREQ 866.0   // change to 868.0 / 915.0 based on your region

SPIClass spi(FSPI);
SX1262 radio = new Module(LORA_NSS, LORA_DIO1, LORA_RST, LORA_BUSY, spi);

BLECharacteristic *bleChar = nullptr;
volatile bool receivedFlag = false;
volatile bool bleConnected = false;

/* ===== BLE->LoRa queue ===== */
static const uint8_t TX_QUEUE_SIZE = 60; // increased for realtime bursts
String txQueue[TX_QUEUE_SIZE];
volatile uint8_t qHead = 0;
volatile uint8_t qTail = 0;
portMUX_TYPE qMux = portMUX_INITIALIZER_UNLOCKED;
volatile bool dropRtAudio = false;

/* ===== BLE frame assembler ===== */
String bleRxBuffer;

static inline bool isRtStart(const String &s) {
  return s.indexOf("\"type\":\"RT_START\"") >= 0;
}

static inline bool isRtStop(const String &s) {
  return s.indexOf("\"type\":\"RT_STOP\"") >= 0;
}

static inline bool isRtAudio(const String &s) {
  return s.indexOf("\"type\":\"RT_AUDIO\"") >= 0;
}

void clearTxQueue() {
  portENTER_CRITICAL(&qMux);
  qHead = 0;
  qTail = 0;
  for (uint8_t i = 0; i < TX_QUEUE_SIZE; i++) {
    txQueue[i] = "";
  }
  portEXIT_CRITICAL(&qMux);
}

bool enqueueTx(const String &msg) {
  bool ok = false;
  portENTER_CRITICAL(&qMux);
  uint8_t next = (qHead + 1) % TX_QUEUE_SIZE;
  if (next != qTail) {
    txQueue[qHead] = msg;
    qHead = next;
    ok = true;
  }
  portEXIT_CRITICAL(&qMux);
  return ok;
}

bool dequeueTx(String &msg) {
  bool ok = false;
  portENTER_CRITICAL(&qMux);
  if (qTail != qHead) {
    msg = txQueue[qTail];
    qTail = (qTail + 1) % TX_QUEUE_SIZE;
    ok = true;
  }
  portEXIT_CRITICAL(&qMux);
  return ok;
}

void setFlag(void) {
  receivedFlag = true;
}

class ServerCB : public BLEServerCallbacks {
  void onConnect(BLEServer*) override {
    bleConnected = true;
    Serial.println("Phone connected");
  }

  void onDisconnect(BLEServer*) override {
    bleConnected = false;
    Serial.println("Phone disconnected");
    BLEDevice::startAdvertising();
  }
};

class CharCB : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic *c) override {
    std::string raw = c->getValue();
    if (raw.empty()) return;

    // Append fragment (do NOT auto-append '\n' here).
    bleRxBuffer += String(raw.c_str());

    // Extract complete newline-framed packets only.
    while (true) {
      int nl = bleRxBuffer.indexOf('\n');
      if (nl < 0) break;

      String frame = bleRxBuffer.substring(0, nl + 1);
      bleRxBuffer.remove(0, nl + 1);

      // PTT stop: flush queued outbound frames immediately.
      if (isRtStop(frame)) {
        clearTxQueue();
        dropRtAudio = true;
      } else if (isRtStart(frame)) {
        dropRtAudio = false;
      } else if (dropRtAudio && isRtAudio(frame)) {
        // Drop stale realtime audio after stop until next start.
        continue;
      }

      if (!enqueueTx(frame)) {
        Serial.println("TX queue full, dropping packet");
      }
    }

    // Safety reset for runaway buffer.
    if (bleRxBuffer.length() > 4096) {
      bleRxBuffer = "";
      Serial.println("BLE RX buffer reset");
    }
  }
};

void setup() {
  Serial.begin(115200);
  delay(200);

  spi.begin(LORA_SCK, LORA_MISO, LORA_MOSI, LORA_NSS);

  int state = radio.begin(LORA_FREQ);
  if (state != RADIOLIB_ERR_NONE) {
    Serial.print("LoRa init failed: ");
    Serial.println(state);
    while (true) delay(1000);
  }

  radio.setSpreadingFactor(7);
  radio.setBandwidth(125.0);
  radio.setCodingRate(5);
  radio.setSyncWord(0x12);

  radio.setDio1Action(setFlag);
  radio.startReceive();

  BLEDevice::init("Heltec_Node_RX");
  BLEServer *server = BLEDevice::createServer();
  server->setCallbacks(new ServerCB());

  BLEService *service = server->createService(SERVICE_UUID);
  bleChar = service->createCharacteristic(
    CHAR_UUID,
    BLECharacteristic::PROPERTY_WRITE |
    BLECharacteristic::PROPERTY_NOTIFY
  );
  bleChar->addDescriptor(new BLE2902());
  bleChar->setCallbacks(new CharCB());

  service->start();
  BLEDevice::startAdvertising();

  Serial.println("Heltec duplex bridge ready");
}

void processTxQueue() {
  String payload;
  if (!dequeueTx(payload)) return;

  radio.standby();
  int state = radio.transmit((uint8_t*)payload.c_str(), payload.length());
  if (state != RADIOLIB_ERR_NONE) {
    Serial.print("LoRa TX failed: ");
    Serial.println(state);
  }
  radio.startReceive();

}

void processLoRaRx() {
  if (!receivedFlag) return;
  receivedFlag = false;

  String incoming;
  int state = radio.readData(incoming);
  if (state == RADIOLIB_ERR_NONE) {
    if (!incoming.endsWith("\n")) incoming += "\n";

    // Keep PTT control deterministic by filtering stale audio after stop.
    if (isRtStop(incoming)) {
      dropRtAudio = true;
      clearTxQueue();
      bleRxBuffer = "";
    } else if (isRtStart(incoming)) {
      dropRtAudio = false;
    } else if (dropRtAudio && isRtAudio(incoming)) {
      radio.startReceive();
      return;
    }

    if (bleConnected && bleChar) {
      bleChar->setValue((uint8_t*)incoming.c_str(), incoming.length());
      bleChar->notify();
    }
  } else {
    Serial.print("LoRa read failed: ");
    Serial.println(state);
  }

  radio.startReceive();
}

void loop() {
  processTxQueue();
  processLoRaRx();
}
