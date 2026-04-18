#include <Arduino.h>
#include <SPI.h>
#include <RadioLib.h>
#include <Preferences.h>
#include <esp_system.h>
#include <mbedtls/gcm.h>

#define LORA_SCK   9
#define LORA_MISO  11
#define LORA_MOSI  10
#define LORA_NSS   8
#define LORA_RST   12
#define LORA_BUSY  13
#define LORA_DIO1  14
#define LORA_FREQ_MHZ  866.0
#define LORA_BW_KHZ    125.0
#define LORA_SF        7
#define LORA_CR        5
#define LORA_SYNCWORD  0x12
#define LORA_POWER_DBM 18
#define LORA_PREAMBLE  8
#define MAX_PACKET_LEN            180
#define MAX_PLAIN_LEN             120
#define PUBKEY_LEN                65
#define MAX_NODE_NAME_LEN         24
#define MAX_DISCOVERY_RESULTS     24

#define TYPE_REGISTER             1
#define TYPE_KEY_FETCH_REQ        2
#define TYPE_KEY_FETCH_RESP       3
#define TYPE_REGISTER_ACK         4
#define TYPE_PRESENCE_UPDATE      5
#define TYPE_KEY_FETCH_ACK        6
#define TYPE_DISCOVER_REQ         10
#define TYPE_DISCOVER_ITEM        11
#define TYPE_DISCOVER_DONE        12
#define TYPE_SERVER_MESSAGE_REQ   21

#define KEY_FETCH_ACK_TIMEOUT_MS  2800
#define KEY_FETCH_ACK_RETRIES     4
#define KEY_FETCH_MIRROR_DELAY_MS 220

#define VERBOSE_LOGS              0
#define LOG_PREFIX                "[Server] "
#define LOGI(msg)                 Serial.println(LOG_PREFIX msg)
#define LOGF(fmt, ...)            Serial.printf(LOG_PREFIX fmt "\n", ##__VA_ARGS__)
#define VLOGF(fmt, ...)           do { if (VERBOSE_LOGS) Serial.printf(LOG_PREFIX fmt "\n", ##__VA_ARGS__); } while (0)

const uint8_t SERVER_KEY[16] = {
  1, 2, 3, 4, 5, 6, 7, 8,
  9, 10, 11, 12, 13, 14, 15, 16
};

struct KnownNode {
  uint8_t id;
  bool present;
  char name[MAX_NODE_NAME_LEN + 1];
  uint8_t publicKey[PUBKEY_LEN];
};

SX1262 radio = new Module(LORA_NSS, LORA_DIO1, LORA_RST, LORA_BUSY);
Preferences prefs;
KnownNode gNodes[MAX_DISCOVERY_RESULTS];
size_t gNodeCount = 0;

bool aesEncryptWithKey(const uint8_t* key, const uint8_t* in, size_t len, uint8_t* out, const uint8_t* iv, uint8_t* tag) {
  mbedtls_gcm_context ctx;
  mbedtls_gcm_init(&ctx);
  int ret = mbedtls_gcm_setkey(&ctx, MBEDTLS_CIPHER_ID_AES, key, 128);
  if (ret == 0) {
    ret = mbedtls_gcm_crypt_and_tag(&ctx, MBEDTLS_GCM_ENCRYPT, len, iv, 12, NULL, 0, in, out, 16, tag);
  }
  mbedtls_gcm_free(&ctx);
  return ret == 0;
}

bool aesDecryptWithKey(const uint8_t* key, const uint8_t* in, size_t len, uint8_t* out, const uint8_t* iv, const uint8_t* tag) {
  mbedtls_gcm_context ctx;
  mbedtls_gcm_init(&ctx);
  int ret = mbedtls_gcm_setkey(&ctx, MBEDTLS_CIPHER_ID_AES, key, 128);
  if (ret == 0) {
    ret = mbedtls_gcm_auth_decrypt(&ctx, len, iv, 12, NULL, 0, tag, 16, in, out);
  }
  mbedtls_gcm_free(&ctx);
  return ret == 0;
}

void fillRandom(uint8_t* out, size_t len) {
  esp_fill_random(out, len);
}

bool encryptPacket(const uint8_t* key, const uint8_t* plain, size_t plainLen, uint8_t* packet, size_t& packetLen) {
  if (plainLen > MAX_PLAIN_LEN) return false;

  uint8_t iv[12];
  uint8_t tag[16];
  uint8_t cipher[MAX_PLAIN_LEN];
  fillRandom(iv, sizeof(iv));

  if (!aesEncryptWithKey(key, plain, plainLen, cipher, iv, tag)) return false;

  memcpy(packet, iv, 12);
  memcpy(packet + 12, tag, 16);
  memcpy(packet + 28, cipher, plainLen);
  packetLen = plainLen + 28;
  return true;
}

bool decryptPacket(const uint8_t* key, const uint8_t* packet, size_t packetLen, uint8_t* plain, size_t& plainLen) {
  if (packetLen < 28 || (packetLen - 28) > MAX_PLAIN_LEN) return false;
  plainLen = packetLen - 28;
  return aesDecryptWithKey(key, packet + 28, plainLen, plain, packet, packet + 12);
}

bool initRadio() {
  SPI.begin(LORA_SCK, LORA_MISO, LORA_MOSI, LORA_NSS);

  int state = radio.begin(
    LORA_FREQ_MHZ,
    LORA_BW_KHZ,
    LORA_SF,
    LORA_CR,
    LORA_SYNCWORD,
    LORA_POWER_DBM,
    LORA_PREAMBLE
  );
  if (state != RADIOLIB_ERR_NONE) {
    LOGF("radio.begin failed: %d", state);
    return false;
  }
  return true;
}

void makeNodeName(char* out, size_t outSize, uint8_t nodeId) {
  if (out == nullptr || outSize == 0) return;
  snprintf(out, outSize, "Node_%u", (unsigned int)nodeId);
}

void saveNodeToPrefs(const KnownNode& node) {
  char keySlot[12];
  char nameSlot[12];
  snprintf(keySlot, sizeof(keySlot), "k%u", node.id);
  snprintf(nameSlot, sizeof(nameSlot), "n%u", node.id);

  prefs.begin("server", false);
  prefs.putBytes(keySlot, node.publicKey, PUBKEY_LEN);
  prefs.putString(nameSlot, node.name);
  prefs.end();
}

bool loadNodeFromPrefs(uint8_t nodeId, KnownNode& node) {
  char keySlot[12];
  char nameSlot[12];
  snprintf(keySlot, sizeof(keySlot), "k%u", nodeId);
  snprintf(nameSlot, sizeof(nameSlot), "n%u", nodeId);

  prefs.begin("server", true);
  const bool hasKey = prefs.getBytesLength(keySlot) == PUBKEY_LEN;
  if (!hasKey) {
    prefs.end();
    return false;
  }

  node.id = nodeId;
  node.present = false;
  prefs.getBytes(keySlot, node.publicKey, PUBKEY_LEN);
  String storedName = prefs.getString(nameSlot, "");
  prefs.end();

  if (storedName.isEmpty()) {
    makeNodeName(node.name, sizeof(node.name), nodeId);
  } else {
    strncpy(node.name, storedName.c_str(), MAX_NODE_NAME_LEN);
    node.name[MAX_NODE_NAME_LEN] = '\0';
  }
  return true;
}

int findNodeIndex(uint8_t nodeId) {
  for (size_t i = 0; i < gNodeCount; i++) {
    if (gNodes[i].id == nodeId) return (int)i;
  }
  return -1;
}

int ensureNode(uint8_t nodeId) {
  int idx = findNodeIndex(nodeId);
  if (idx >= 0) return idx;
  if (gNodeCount >= MAX_DISCOVERY_RESULTS) return -1;

  KnownNode node;
  memset(&node, 0, sizeof(node));
  if (!loadNodeFromPrefs(nodeId, node)) {
    node.id = nodeId;
    node.present = false;
    makeNodeName(node.name, sizeof(node.name), nodeId);
  }
  gNodes[gNodeCount] = node;
  idx = (int)gNodeCount;
  gNodeCount++;
  return idx;
}

void loadKnownNodes() {
  for (uint8_t id = 1; id <= 32; id++) {
    KnownNode node;
    memset(&node, 0, sizeof(node));
    if (!loadNodeFromPrefs(id, node)) continue;
    if (gNodeCount >= MAX_DISCOVERY_RESULTS) break;
    gNodes[gNodeCount++] = node;
  }
}

bool transmitPacket(const uint8_t* data, size_t len, const char* label) {
  int state = radio.transmit(data, len);
  if (state == RADIOLIB_ERR_NONE) {
    VLOGF("%s sent bytes=%u", label, (unsigned int)len);
    return true;
  }
  LOGF("%s failed: %d", label, state);
  return false;
}

bool sendEncryptedPlain(const uint8_t* plain, size_t plainLen, const char* label) {
  uint8_t packet[MAX_PACKET_LEN];
  size_t packetLen = 0;
  if (!encryptPacket(SERVER_KEY, plain, plainLen, packet, packetLen)) {
    LOGF("%s encryption failed", label);
    return false;
  }
  return transmitPacket(packet, packetLen, label);
}

void sendRegisterAck(uint8_t requesterId) {
  uint8_t plain[2];
  plain[0] = TYPE_REGISTER_ACK;
  plain[1] = requesterId;
  sendEncryptedPlain(plain, sizeof(plain), "REGISTER_ACK");
}

bool sendKeyResponse(uint8_t requesterId, uint8_t targetId, const KnownNode& target) {
  const size_t nameLen = strlen(target.name);
  uint8_t plain[4 + MAX_NODE_NAME_LEN + PUBKEY_LEN];
  size_t plainLen = 0;
  plain[plainLen++] = TYPE_KEY_FETCH_RESP;
  plain[plainLen++] = requesterId;
  plain[plainLen++] = targetId;
  plain[plainLen++] = (uint8_t)nameLen;
  memcpy(plain + plainLen, target.name, nameLen);
  plainLen += nameLen;
  memcpy(plain + plainLen, target.publicKey, PUBKEY_LEN);
  plainLen += PUBKEY_LEN;
  return sendEncryptedPlain(plain, plainLen, "KEY_FETCH_RESP");
}

void sendDiscoverItem(uint8_t requesterId, const KnownNode& node) {
  const size_t nameLen = strlen(node.name);
  uint8_t plain[5 + MAX_NODE_NAME_LEN];
  size_t plainLen = 0;
  plain[plainLen++] = TYPE_DISCOVER_ITEM;
  plain[plainLen++] = requesterId;
  plain[plainLen++] = node.id;
  plain[plainLen++] = node.present ? 0x01 : 0x00;
  plain[plainLen++] = (uint8_t)nameLen;
  memcpy(plain + plainLen, node.name, nameLen);
  plainLen += nameLen;
  sendEncryptedPlain(plain, plainLen, "DISCOVER_ITEM");
}

void sendDiscoverDone(uint8_t requesterId, uint8_t count) {
  uint8_t plain[3];
  plain[0] = TYPE_DISCOVER_DONE;
  plain[1] = requesterId;
  plain[2] = count;
  sendEncryptedPlain(plain, sizeof(plain), "DISCOVER_DONE");
}

void relayPeerPacket(uint8_t sourceId, uint8_t targetId, const uint8_t* relayPacket, uint8_t relayLen) {
  int state = radio.transmit(relayPacket, relayLen);
  if (state == RADIOLIB_ERR_NONE) {
    LOGF("Forwarded opaque payload from node %u to node %u", (unsigned int)sourceId, (unsigned int)targetId);
  } else {
    LOGF("Forward transmit failed: %d", state);
  }
}

void handleRegister(const uint8_t* plain, size_t plainLen) {
  if (plainLen < (size_t)(3 + PUBKEY_LEN)) {
    LOGI("REGISTER too short");
    return;
  }

  const uint8_t nodeId = plain[1];
  const uint8_t nameLen = plain[2];
  if ((size_t)(3 + nameLen + PUBKEY_LEN) != plainLen) {
    LOGI("REGISTER bad length");
    return;
  }

  int idx = ensureNode(nodeId);
  if (idx < 0) {
    LOGI("REGISTER node table full");
    return;
  }

  KnownNode& node = gNodes[idx];
  if (nameLen > 0) {
    size_t copyLen = nameLen > MAX_NODE_NAME_LEN ? MAX_NODE_NAME_LEN : nameLen;
    memcpy(node.name, plain + 3, copyLen);
    node.name[copyLen] = '\0';
  } else {
    makeNodeName(node.name, sizeof(node.name), nodeId);
  }
  memcpy(node.publicKey, plain + 3 + nameLen, PUBKEY_LEN);
  saveNodeToPrefs(node);

  LOGF("Registered node %u name=%s", (unsigned int)nodeId, node.name);
  sendRegisterAck(nodeId);
}

void handlePresenceUpdate(const uint8_t* plain, size_t plainLen) {
  if (plainLen != 3) return;
  const uint8_t nodeId = plain[1];
  const bool present = plain[2] != 0;
  int idx = ensureNode(nodeId);
  if (idx < 0) return;
  gNodes[idx].present = present;
  VLOGF("Presence node=%u attached=%s", (unsigned int)nodeId, present ? "yes" : "no");
}

void handleDiscoverRequest(const uint8_t* plain, size_t plainLen) {
  if (plainLen != 2) return;
  const uint8_t requesterId = plain[1];
  uint8_t count = 0;

  LOGF("DISCOVER request from node %u", (unsigned int)requesterId);

  for (size_t i = 0; i < gNodeCount; i++) {
    if (gNodes[i].id == requesterId) continue;
    if (!gNodes[i].present) continue;
    sendDiscoverItem(requesterId, gNodes[i]);
    count++;
    delay(70);
  }
  LOGF("DISCOVER done for node %u count=%u", (unsigned int)requesterId, (unsigned int)count);
  sendDiscoverDone(requesterId, count);
}

void dispatchPlainPacket(const uint8_t* plain, size_t plainLen);

bool waitForKeyFetchAck(uint8_t nodeId, uint8_t peerId, unsigned long timeoutMs) {
  const unsigned long deadline = millis() + timeoutMs;
  while ((long)(deadline - millis()) > 0) {
    uint8_t packet[MAX_PACKET_LEN];
    int state = radio.receive(packet, sizeof(packet));

    if (state == RADIOLIB_ERR_RX_TIMEOUT) {
      delay(6);
      continue;
    }
    if (state < 0) {
      delay(6);
      continue;
    }

    const size_t len = radio.getPacketLength();
    if (len == 0 || len > MAX_PACKET_LEN) {
      continue;
    }

    uint8_t plainBuf[MAX_PLAIN_LEN];
    size_t plainLen = 0;
    if (!decryptPacket(SERVER_KEY, packet, len, plainBuf, plainLen) || plainLen == 0) {
      continue;
    }

    if (plainBuf[0] == TYPE_KEY_FETCH_ACK && plainLen == 3 &&
        plainBuf[1] == nodeId && plainBuf[2] == peerId) {
      LOGF("KEY_FETCH_ACK node=%u peer=%u", (unsigned int)nodeId, (unsigned int)peerId);
      return true;
    }

    dispatchPlainPacket(plainBuf, plainLen);
  }
  return false;
}

bool sendKeyResponseWithAck(uint8_t requesterId, uint8_t targetId, const KnownNode& target) {
  for (uint8_t attempt = 1; attempt <= KEY_FETCH_ACK_RETRIES; attempt++) {
    if (!sendKeyResponse(requesterId, targetId, target)) {
      delay(KEY_FETCH_MIRROR_DELAY_MS);
      continue;
    }
    if (waitForKeyFetchAck(requesterId, targetId, KEY_FETCH_ACK_TIMEOUT_MS)) {
      return true;
    }
    LOGF("KEY_FETCH_RESP ack timeout requester=%u peer=%u attempt=%u",
         (unsigned int)requesterId,
         (unsigned int)targetId,
         (unsigned int)attempt);
    delay(KEY_FETCH_MIRROR_DELAY_MS + ((unsigned long)attempt * 70UL));
  }
  return false;
}

void handleKeyFetchRequest(const uint8_t* plain, size_t plainLen) {
  if (plainLen != 3) return;
  const uint8_t requesterId = plain[1];
  const uint8_t targetId = plain[2];
  LOGF("KEY_FETCH requester=%u target=%u", (unsigned int)requesterId, (unsigned int)targetId);
  int idx = findNodeIndex(targetId);
  if (idx < 0) {
    LOGF("KEY_FETCH target missing id=%u", (unsigned int)targetId);
    return;
  }
  const bool requesterAcked = sendKeyResponseWithAck(requesterId, targetId, gNodes[idx]);
  if (!requesterAcked) {
    LOGF("KEY_FETCH requester ack failed requester=%u target=%u",
         (unsigned int)requesterId,
         (unsigned int)targetId);
    return;
  }

  delay(KEY_FETCH_MIRROR_DELAY_MS);

  const int requesterIdx = findNodeIndex(requesterId);
  if (requesterIdx >= 0 && requesterId != targetId) {
    const bool mirroredAcked =
        sendKeyResponseWithAck(targetId, requesterId, gNodes[requesterIdx]);
    LOGF("KEY_FETCH mirrored requester=%u target=%u ack=%s",
         (unsigned int)requesterId,
         (unsigned int)targetId,
         mirroredAcked ? "ok" : "timeout");
  }
}

void handleRelayRequest(const uint8_t* plain, size_t plainLen) {
  if (plainLen < 4) return;
  const uint8_t sourceId = plain[1];
  const uint8_t targetId = plain[2];
  const uint8_t relayLen = plain[3];
  if ((size_t)(relayLen + 4) != plainLen || relayLen > MAX_PACKET_LEN) {
    LOGI("Invalid relay length");
    return;
  }
  relayPeerPacket(sourceId, targetId, plain + 4, relayLen);
}

void dispatchPlainPacket(const uint8_t* plain, size_t plainLen) {
  if (plain == nullptr || plainLen == 0) return;
  const uint8_t type = plain[0];
  VLOGF("Server packet type=%u", (unsigned int)type);

  if (type == TYPE_REGISTER) {
    handleRegister(plain, plainLen);
    return;
  }

  if (type == TYPE_PRESENCE_UPDATE) {
    handlePresenceUpdate(plain, plainLen);
    return;
  }

  if (type == TYPE_DISCOVER_REQ) {
    handleDiscoverRequest(plain, plainLen);
    return;
  }

  if (type == TYPE_KEY_FETCH_REQ) {
    handleKeyFetchRequest(plain, plainLen);
    return;
  }

  if (type == TYPE_KEY_FETCH_ACK) {
    return;
  }

  if (type == TYPE_SERVER_MESSAGE_REQ) {
    handleRelayRequest(plain, plainLen);
    return;
  }

  LOGI("Unexpected encrypted packet");
}

void handleEncryptedPacket(const uint8_t* packet, size_t len) {
  uint8_t plain[MAX_PLAIN_LEN];
  size_t plainLen = 0;

  if (!decryptPacket(SERVER_KEY, packet, len, plain, plainLen)) return;
  if (plainLen == 0) return;

  dispatchPlainPacket(plain, plainLen);
}

void setup() {
  Serial.begin(115200);

  if (!initRadio()) {
    LOGI("LoRa init failed");
    while (true) delay(1000);
  }

  loadKnownNodes();
  LOGI("Server Ready");
  LOGI("Waiting for encrypted register, presence, discover, key-fetch, and relay packets");
}

void loop() {
  uint8_t packet[MAX_PACKET_LEN];
  int state = radio.receive(packet, sizeof(packet));

  if (state == RADIOLIB_ERR_RX_TIMEOUT) return;
  if (state < 0) {
    VLOGF("Receive failed: %d", state);
    return;
  }

  size_t len = radio.getPacketLength();
  if (len == 0 || len > MAX_PACKET_LEN) {
    VLOGF("Invalid packet length");
    return;
  }

  VLOGF("Packet received, bytes=%u", (unsigned int)len);
  handleEncryptedPacket(packet, len);
}
