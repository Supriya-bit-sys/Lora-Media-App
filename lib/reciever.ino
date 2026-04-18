#include <Arduino.h>
#include <SPI.h>
#include <BLEDevice.h>
#include <BLEUtils.h>
#include <BLEServer.h>
#include <BLE2902.h>
#include <RadioLib.h>
#include <Preferences.h>
#include <esp_system.h>
#include <mbedtls/gcm.h>
#include <mbedtls/sha256.h>
#include <mbedtls/ecp.h>
#include <mbedtls/ecdh.h>
#include <mbedtls/ctr_drbg.h>
#include <mbedtls/entropy.h>

#define LOCAL_ID 2
#define DEVICE_NAME "Heltec_Receiver"
#define LOCAL_NAME "Heltec_Receiver"

#define BLE_SERVICE_UUID           "12345678-1234-1234-1234-1234567890ab"
#define BLE_CHARACTERISTIC_UUID    "abcd1234-5678-1234-5678-abcdef123456"

#define LORA_SCK                   9
#define LORA_MISO                  11
#define LORA_MOSI                  10
#define LORA_NSS                   8
#define LORA_RST                   12
#define LORA_BUSY                  13
#define LORA_DIO1                  14

#define LORA_FREQ_MHZ              866.0
#define LORA_BW_KHZ                125.0
#define LORA_SF                    7
#define LORA_CR                    5
#define LORA_SYNCWORD              0x12
#define LORA_POWER_DBM             18
#define LORA_PREAMBLE              8
#define LORA_PACKET_MAX_BYTES      120
#define LORA_INTER_PACKET_DELAY_MS 120
#define LORA_RX_TO_TX_GUARD_MS     100
#define LORA_TX_TO_RX_GUARD_MS     80
#define LORA_ACK_TIMEOUT_MS        1000
#define LORA_ACK_MAX_RETRIES       6

#define TRANSPORT_MAGIC_LO         0xB5
#define TRANSPORT_MAGIC_HI         0x62
#define TRANSPORT_PREFIX_BYTES     11
#define TRANSPORT_MAX_PACKET_BYTES 8192
#define BLE_NOTIFY_CHUNK_BYTES     180
#define BLE_PACKET_BUFFER_BYTES    8192
#define BLE_PENDING_QUEUE_DEPTH    8

#define MAX_PLAIN_LEN              120
#define PUBKEY_LEN                 65
#define PRIVKEY_LEN                32
#define SESSION_KEY_LEN            16
#define MAX_PEERS                  24
#define MAX_NAME_LEN               24
#define SECURE_FRAME_PAYLOAD_BYTES 60

#define TYPE_REGISTER              1
#define TYPE_KEY_FETCH_REQ         2
#define TYPE_KEY_FETCH_RESP        3
#define TYPE_REGISTER_ACK          4
#define TYPE_PRESENCE_UPDATE       5
#define TYPE_KEY_FETCH_ACK         6
#define TYPE_DISCOVER_REQ          10
#define TYPE_DISCOVER_ITEM         11
#define TYPE_DISCOVER_DONE         12
#define TYPE_SERVER_MESSAGE_REQ    21

#define TYPE_SECURE_FRAME          30
#define TYPE_DELIVERY_ACK          31

#define APP_DISCOVER_REQ           18
#define APP_PEER_ITEM              19
#define APP_PEER_DONE              20
#define APP_SELECT_PEER_REQ        21
#define APP_SELECT_PEER_RESP       22
#define APP_STATUS                 23
#define APP_MEDIA_READY            24
#define APP_INBOUND_PEER           25

#define APP_ACK_ROUTE_DELAY_MS     340

#define VERBOSE_LOGS               0
#define LOG_PREFIX                 "[Receiver] "
#define LOGI(msg)                  Serial.println(LOG_PREFIX msg)
#define LOGF(fmt, ...)             Serial.printf(LOG_PREFIX fmt "\n", ##__VA_ARGS__)
#define VLOGF(fmt, ...)            do { if (VERBOSE_LOGS) Serial.printf(LOG_PREFIX fmt "\n", ##__VA_ARGS__); } while (0)

static const uint8_t SERVER_KEY[16] = {
  1, 2, 3, 4, 5, 6, 7, 8,
  9, 10, 11, 12, 13, 14, 15, 16
};

struct KnownPeer {
  uint8_t id;
  bool attached;
  bool keyKnown;
  char name[MAX_NAME_LEN + 1];
  uint8_t publicKey[PUBKEY_LEN];
};

struct AwaitingAckState {
  bool active;
  uint8_t peerId;
  uint16_t frameId;
  uint8_t chunkIndex;
};

SX1262 radio(new Module(8, 14, 12, 13));
BLECharacteristic* gTransportChar = nullptr;
Preferences gPrefs;

volatile bool gDeviceConnected = false;
volatile bool gPresenceDirty = false;
volatile unsigned long gLastRxMs = 0;
volatile unsigned long gLastTxMs = 0;

uint8_t gBlePacketBuffer[BLE_PACKET_BUFFER_BYTES];
size_t gBlePacketLength = 0;
size_t gBlePacketExpected = 0;
uint8_t gPendingBleTransportPackets[BLE_PENDING_QUEUE_DEPTH][BLE_PACKET_BUFFER_BYTES];
size_t gPendingBleTransportLengths[BLE_PENDING_QUEUE_DEPTH];
volatile uint8_t gPendingBleTransportHead = 0;
volatile uint8_t gPendingBleTransportTail = 0;
volatile uint8_t gPendingBleTransportCount = 0;

KnownPeer gPeers[MAX_PEERS];
size_t gPeerCount = 0;
uint8_t gSelectedPeerId = 0;
uint8_t gPendingSelectPeerId = 0;
uint8_t gPendingKeyFetchId = 0;
bool gRegisterPending = false;
bool gDiscoverPending = false;
bool gKeyFetchPending = false;
bool gDiscoverNeedsPresenceRefresh = false;
unsigned long gNextRegisterAttemptMs = 0;
unsigned long gNextDiscoverAttemptMs = 0;
unsigned long gNextKeyFetchAttemptMs = 0;
uint8_t gRegisterAttempts = 0;
uint8_t gDiscoverAttempts = 0;
uint8_t gKeyFetchAttempts = 0;

uint16_t gNextSecureFrameId = 1;
uint16_t gRxFrameId = 0;
uint8_t gRxExpectedChunks = 0;
uint8_t gRxNextChunk = 0;
uint8_t gRxPacketBuffer[TRANSPORT_MAX_PACKET_BYTES];
size_t gRxPacketLength = 0;
uint8_t gRxSourcePeerId = 0;
uint8_t gPhoneWrapBuffer[TRANSPORT_PREFIX_BYTES + 1 + TRANSPORT_MAX_PACKET_BYTES];

AwaitingAckState gAwaitingAck = { false, 0, 0, 0 };

uint8_t gLocalPrivateKey[PRIVKEY_LEN];
uint8_t gLocalPublicKey[PUBKEY_LEN];
bool gIdentityReady = false;

void resetBlePacketAssembly() {
  gBlePacketLength = 0;
  gBlePacketExpected = 0;
}

void resetRxAssembly(const char* reason) {
  gRxFrameId = 0;
  gRxExpectedChunks = 0;
  gRxNextChunk = 0;
  gRxPacketLength = 0;
  gRxSourcePeerId = 0;
  if (reason != nullptr) {
    VLOGF("RX assembly reset: %s", reason);
  }
}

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

unsigned long computeKeyFetchRetryDelayMs(uint8_t attemptNumber) {
  return 700UL + ((unsigned long)LOCAL_ID * 170UL) + ((unsigned long)attemptNumber * 380UL);
}

void waitForRadioTurnaround() {
  const unsigned long rxReadyAt = gLastRxMs + LORA_RX_TO_TX_GUARD_MS;
  const unsigned long txReadyAt = gLastTxMs + LORA_INTER_PACKET_DELAY_MS;
  unsigned long readyAt = rxReadyAt > txReadyAt ? rxReadyAt : txReadyAt;

  while ((long)(readyAt - millis()) > 0) {
    pumpRadio();
    delay(2);
  }
}

void fillRandom(uint8_t* out, size_t len) {
  esp_fill_random(out, len);
}

bool encryptPacket(const uint8_t* key, const uint8_t* plain, size_t plainLen, uint8_t* packet, size_t& packetLen) {
  if (plain == nullptr || plainLen > MAX_PLAIN_LEN) return false;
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
  if (packet == nullptr || packetLen < 28 || (packetLen - 28) > MAX_PLAIN_LEN) return false;
  plainLen = packetLen - 28;
  return aesDecryptWithKey(key, packet + 28, plainLen, plain, packet, packet + 12);
}

bool initCtrDrbg(mbedtls_ctr_drbg_context* ctrDrbg, mbedtls_entropy_context* entropy) {
  const char* pers = LOCAL_NAME;
  mbedtls_ctr_drbg_init(ctrDrbg);
  mbedtls_entropy_init(entropy);
  return mbedtls_ctr_drbg_seed(
           ctrDrbg,
           mbedtls_entropy_func,
           entropy,
           reinterpret_cast<const unsigned char*>(pers),
           strlen(pers)
         ) == 0;
}

bool saveIdentity() {
  gPrefs.begin("identity", false);
  bool ok = gPrefs.putBytes("priv", gLocalPrivateKey, PRIVKEY_LEN) == PRIVKEY_LEN;
  ok = ok && (gPrefs.putBytes("pub", gLocalPublicKey, PUBKEY_LEN) == PUBKEY_LEN);
  gPrefs.end();
  return ok;
}

bool loadIdentity() {
  gPrefs.begin("identity", true);
  bool ok = gPrefs.getBytesLength("priv") == PRIVKEY_LEN &&
            gPrefs.getBytesLength("pub") == PUBKEY_LEN;
  if (ok) {
    gPrefs.getBytes("priv", gLocalPrivateKey, PRIVKEY_LEN);
    gPrefs.getBytes("pub", gLocalPublicKey, PUBKEY_LEN);
  }
  gPrefs.end();
  return ok;
}

bool generateIdentity() {
  mbedtls_ctr_drbg_context ctrDrbg;
  mbedtls_entropy_context entropy;
  mbedtls_ecp_group group;
  mbedtls_mpi d;
  mbedtls_ecp_point q;
  bool ok = false;
  size_t publicLen = 0;

  mbedtls_ecp_group_init(&group);
  mbedtls_mpi_init(&d);
  mbedtls_ecp_point_init(&q);

  if (!initCtrDrbg(&ctrDrbg, &entropy)) goto cleanup;
  if (mbedtls_ecp_group_load(&group, MBEDTLS_ECP_DP_SECP256R1) != 0) goto cleanup;
  if (mbedtls_ecp_gen_keypair(&group, &d, &q, mbedtls_ctr_drbg_random, &ctrDrbg) != 0) goto cleanup;
  if (mbedtls_mpi_write_binary(&d, gLocalPrivateKey, PRIVKEY_LEN) != 0) goto cleanup;
  if (mbedtls_ecp_point_write_binary(&group, &q, MBEDTLS_ECP_PF_UNCOMPRESSED, &publicLen, gLocalPublicKey, PUBKEY_LEN) != 0) goto cleanup;
  if (publicLen != PUBKEY_LEN) goto cleanup;
  ok = saveIdentity();

cleanup:
  mbedtls_ecp_point_free(&q);
  mbedtls_mpi_free(&d);
  mbedtls_ecp_group_free(&group);
  mbedtls_ctr_drbg_free(&ctrDrbg);
  mbedtls_entropy_free(&entropy);
  return ok;
}

bool loadOrCreateIdentity() {
  if (loadIdentity()) return true;
  return generateIdentity();
}

bool deriveSessionKey(const uint8_t* peerPublicKey, uint8_t* sessionKey) {
  uint8_t sharedSecret[PRIVKEY_LEN];
  uint8_t hash[32];
  mbedtls_sha256_context sha;
  mbedtls_ctr_drbg_context ctrDrbg;
  mbedtls_entropy_context entropy;
  mbedtls_ecp_group group;
  mbedtls_ecp_point peerPoint;
  mbedtls_mpi d;
  mbedtls_mpi z;
  bool ok = false;

  mbedtls_ecp_group_init(&group);
  mbedtls_ecp_point_init(&peerPoint);
  mbedtls_mpi_init(&d);
  mbedtls_mpi_init(&z);

  if (!initCtrDrbg(&ctrDrbg, &entropy)) goto cleanup;
  if (mbedtls_ecp_group_load(&group, MBEDTLS_ECP_DP_SECP256R1) != 0) goto cleanup;
  if (mbedtls_mpi_read_binary(&d, gLocalPrivateKey, PRIVKEY_LEN) != 0) goto cleanup;
  if (mbedtls_ecp_point_read_binary(&group, &peerPoint, peerPublicKey, PUBKEY_LEN) != 0) goto cleanup;
  if (mbedtls_ecdh_compute_shared(&group, &z, &peerPoint, &d, mbedtls_ctr_drbg_random, &ctrDrbg) != 0) goto cleanup;
  if (mbedtls_mpi_write_binary(&z, sharedSecret, sizeof(sharedSecret)) != 0) goto cleanup;

  mbedtls_sha256_init(&sha);
  mbedtls_sha256_starts(&sha, 0);
  mbedtls_sha256_update(&sha, sharedSecret, sizeof(sharedSecret));
  mbedtls_sha256_finish(&sha, hash);
  mbedtls_sha256_free(&sha);
  memcpy(sessionKey, hash, SESSION_KEY_LEN);
  ok = true;

cleanup:
  mbedtls_mpi_free(&z);
  mbedtls_mpi_free(&d);
  mbedtls_ecp_point_free(&peerPoint);
  mbedtls_ecp_group_free(&group);
  mbedtls_ctr_drbg_free(&ctrDrbg);
  mbedtls_entropy_free(&entropy);
  return ok;
}

int findPeerIndex(uint8_t id) {
  for (size_t i = 0; i < gPeerCount; i++) {
    if (gPeers[i].id == id) return (int)i;
  }
  return -1;
}

void setPeerName(KnownPeer& peer, const char* name) {
  if (name == nullptr || name[0] == '\0') {
    snprintf(peer.name, sizeof(peer.name), "Peer %u", (unsigned int)peer.id);
    return;
  }
  strncpy(peer.name, name, MAX_NAME_LEN);
  peer.name[MAX_NAME_LEN] = '\0';
}

bool loadStoredPeer(uint8_t id, uint8_t* pubKeyOut, char* nameOut) {
  char keySlot[12];
  char nameSlot[12];
  snprintf(keySlot, sizeof(keySlot), "k%u", id);
  snprintf(nameSlot, sizeof(nameSlot), "n%u", id);

  gPrefs.begin("peers", true);
  const bool hasKey = gPrefs.getBytesLength(keySlot) == PUBKEY_LEN;
  if (hasKey) {
    gPrefs.getBytes(keySlot, pubKeyOut, PUBKEY_LEN);
  }
  String storedName = gPrefs.getString(nameSlot, "");
  gPrefs.end();

  if (nameOut != nullptr) {
    strncpy(nameOut, storedName.c_str(), MAX_NAME_LEN);
    nameOut[MAX_NAME_LEN] = '\0';
  }
  return hasKey;
}

void saveStoredPeer(uint8_t id, const uint8_t* pubKey, const char* name) {
  char keySlot[12];
  char nameSlot[12];
  snprintf(keySlot, sizeof(keySlot), "k%u", id);
  snprintf(nameSlot, sizeof(nameSlot), "n%u", id);

  gPrefs.begin("peers", false);
  gPrefs.putBytes(keySlot, pubKey, PUBKEY_LEN);
  gPrefs.putString(nameSlot, name == nullptr ? "" : String(name));
  gPrefs.end();
}

int ensurePeer(uint8_t id, const char* name = nullptr) {
  int idx = findPeerIndex(id);
  if (idx >= 0) {
    if (name != nullptr && name[0] != '\0') {
      setPeerName(gPeers[idx], name);
    }
    return idx;
  }
  if (gPeerCount >= MAX_PEERS) return -1;

  KnownPeer& peer = gPeers[gPeerCount];
  memset(&peer, 0, sizeof(peer));
  peer.id = id;
  setPeerName(peer, name);
  peer.keyKnown = loadStoredPeer(id, peer.publicKey, peer.name);
  idx = (int)gPeerCount;
  gPeerCount++;
  return idx;
}

void loadStoredPeers() {
  for (uint8_t id = 1; id <= 32; id++) {
    if (id == LOCAL_ID) continue;
    uint8_t pubKey[PUBKEY_LEN];
    char name[MAX_NAME_LEN + 1];
    if (!loadStoredPeer(id, pubKey, name)) continue;
    int idx = ensurePeer(id, name);
    if (idx < 0) continue;
    memcpy(gPeers[idx].publicKey, pubKey, PUBKEY_LEN);
    gPeers[idx].keyKnown = true;
  }
}

size_t appendString8(uint8_t* out, size_t capacity, const char* value) {
  const size_t len = value == nullptr ? 0 : strlen(value);
  if (len > 255 || (len + 1) > capacity) return 0;
  out[0] = (uint8_t)len;
  if (len > 0) memcpy(out + 1, value, len);
  return len + 1;
}

bool isAckStyleTransportType(uint8_t type) {
  switch (type) {
    case 2:
    case 7:
    case 8:
    case 9:
    case 12:
    case 13:
    case 14:
    case 15:
    case 16:
      return true;
    default:
      return false;
  }
}

size_t buildTransportPacket(
    uint8_t type,
    const uint8_t* header,
    uint8_t headerLen,
    const uint8_t* payload,
    uint16_t payloadLen,
    uint8_t* out,
    size_t capacity) {
  const size_t totalLen = TRANSPORT_PREFIX_BYTES + headerLen + payloadLen;
  if (out == nullptr || totalLen > capacity) return 0;

  out[0] = TRANSPORT_MAGIC_LO;
  out[1] = TRANSPORT_MAGIC_HI;
  out[2] = 1;
  out[3] = type;
  out[4] = headerLen;
  out[5] = payloadLen & 0xFF;
  out[6] = (payloadLen >> 8) & 0xFF;
  if (headerLen > 0 && header != nullptr) memcpy(out + TRANSPORT_PREFIX_BYTES, header, headerLen);
  if (payloadLen > 0 && payload != nullptr) memcpy(out + TRANSPORT_PREFIX_BYTES + headerLen, payload, payloadLen);

  uint32_t crc = 0xFFFFFFFFu;
  for (size_t i = 2; i < 7; i++) {
    crc ^= out[i];
    for (int bit = 0; bit < 8; bit++) {
      crc = (crc & 1u) ? ((crc >> 1) ^ 0xEDB88320u) : (crc >> 1);
    }
  }
  if (headerLen > 0 && header != nullptr) {
    for (size_t i = 0; i < headerLen; i++) {
      crc ^= header[i];
      for (int bit = 0; bit < 8; bit++) {
        crc = (crc & 1u) ? ((crc >> 1) ^ 0xEDB88320u) : (crc >> 1);
      }
    }
  }
  if (payloadLen > 0 && payload != nullptr) {
    for (size_t i = 0; i < payloadLen; i++) {
      crc ^= payload[i];
      for (int bit = 0; bit < 8; bit++) {
        crc = (crc & 1u) ? ((crc >> 1) ^ 0xEDB88320u) : (crc >> 1);
      }
    }
  }
  crc ^= 0xFFFFFFFFu;
  out[7] = crc & 0xFF;
  out[8] = (crc >> 8) & 0xFF;
  out[9] = (crc >> 16) & 0xFF;
  out[10] = (crc >> 24) & 0xFF;
  return totalLen;
}

void notifyPhoneBytes(const uint8_t* data, size_t len) {
  if (!gDeviceConnected || gTransportChar == nullptr || data == nullptr || len == 0) return;
  size_t offset = 0;
  while (offset < len) {
    const size_t chunkLen = (len - offset) > BLE_NOTIFY_CHUNK_BYTES ? BLE_NOTIFY_CHUNK_BYTES : (len - offset);
    gTransportChar->setValue(const_cast<uint8_t*>(data + offset), chunkLen);
    gTransportChar->notify();
    offset += chunkLen;
    delay(12);
  }
}

void notifyPhonePeerPacket(uint8_t peerId, const uint8_t* data, size_t len) {
  uint8_t header[1] = { peerId };
  size_t packetLen = buildTransportPacket(
    APP_INBOUND_PEER,
    header,
    1,
    data,
    (uint16_t)len,
    gPhoneWrapBuffer,
    sizeof(gPhoneWrapBuffer)
  );
  if (packetLen > 0) {
    LOGF("Forwarding peer packet to phone peer=%u innerType=%u innerBytes=%u wrappedBytes=%u",
         (unsigned int)peerId,
         len >= 4 ? (unsigned int)data[3] : 0U,
         (unsigned int)len,
         (unsigned int)packetLen);
    notifyPhoneBytes(gPhoneWrapBuffer, packetLen);
  }
}

bool transmitPacket(const uint8_t* data, size_t len, const char* label) {
  waitForRadioTurnaround();
  int state = radio.transmit(data, len);
  gLastTxMs = millis();
  if (state == RADIOLIB_ERR_NONE) {
    VLOGF("%s sent bytes=%u", label, (unsigned int)len);
  } else {
    LOGF("%s failed: %d", label, state);
  }
  return state == RADIOLIB_ERR_NONE;
}

bool sendEncryptedPlain(const uint8_t* plain, size_t plainLen, const char* label) {
  uint8_t packet[LORA_PACKET_MAX_BYTES];
  size_t packetLen = 0;
  if (!encryptPacket(SERVER_KEY, plain, plainLen, packet, packetLen)) return false;
  return transmitPacket(packet, packetLen, label);
}

void sendStatusToPhone() {
  uint8_t header[2 + 1 + MAX_NAME_LEN + 1];
  size_t pos = 0;
  header[pos++] = gSelectedPeerId != 0 ? 0x01 : 0x00;
  header[pos++] = gSelectedPeerId;
  const char* name = "";
  if (gSelectedPeerId != 0) {
    int idx = findPeerIndex(gSelectedPeerId);
    if (idx >= 0) name = gPeers[idx].name;
  }
  size_t nameLen = appendString8(header + pos, sizeof(header) - pos, name);
  if (nameLen == 0) return;
  pos += nameLen;

  uint8_t packet[TRANSPORT_PREFIX_BYTES + sizeof(header)];
  size_t packetLen = buildTransportPacket(APP_STATUS, header, (uint8_t)pos, nullptr, 0, packet, sizeof(packet));
  if (packetLen > 0) notifyPhoneBytes(packet, packetLen);
}

void sendMediaReadyToPhone() {
  uint8_t packet[TRANSPORT_PREFIX_BYTES];
  size_t packetLen = buildTransportPacket(APP_MEDIA_READY, nullptr, 0, nullptr, 0, packet, sizeof(packet));
  if (packetLen > 0) notifyPhoneBytes(packet, packetLen);
}

void sendPeerItemToPhone(const KnownPeer& peer, bool selected) {
  uint8_t header[2 + 1 + MAX_NAME_LEN + 1];
  uint8_t flags = 0;
  if (peer.attached) flags |= 0x01;
  if (peer.keyKnown) flags |= 0x02;
  if (selected) flags |= 0x04;

  size_t pos = 0;
  header[pos++] = peer.id;
  header[pos++] = flags;
  size_t nameLen = appendString8(header + pos, sizeof(header) - pos, peer.name);
  if (nameLen == 0) return;
  pos += nameLen;

  uint8_t packet[TRANSPORT_PREFIX_BYTES + sizeof(header)];
  size_t packetLen = buildTransportPacket(APP_PEER_ITEM, header, (uint8_t)pos, nullptr, 0, packet, sizeof(packet));
  if (packetLen > 0) notifyPhoneBytes(packet, packetLen);
}

void sendPeerDoneToPhone(uint8_t count) {
  uint8_t header[1] = { count };
  uint8_t packet[TRANSPORT_PREFIX_BYTES + 1];
  size_t packetLen = buildTransportPacket(APP_PEER_DONE, header, 1, nullptr, 0, packet, sizeof(packet));
  if (packetLen > 0) notifyPhoneBytes(packet, packetLen);
}

void sendSelectPeerResponseToPhone(uint8_t peerId, bool selected) {
  int idx = findPeerIndex(peerId);
  if (idx < 0) return;

  uint8_t header[2 + 1 + MAX_NAME_LEN + 1];
  uint8_t flags = 0;
  if (gPeers[idx].attached) flags |= 0x01;
  if (gPeers[idx].keyKnown) flags |= 0x02;
  if (selected) flags |= 0x04;

  size_t pos = 0;
  header[pos++] = peerId;
  header[pos++] = flags;
  size_t nameLen = appendString8(header + pos, sizeof(header) - pos, gPeers[idx].name);
  if (nameLen == 0) return;
  pos += nameLen;

  uint8_t packet[TRANSPORT_PREFIX_BYTES + sizeof(header)];
  size_t packetLen = buildTransportPacket(APP_SELECT_PEER_RESP, header, (uint8_t)pos, nullptr, 0, packet, sizeof(packet));
  if (packetLen > 0) notifyPhoneBytes(packet, packetLen);
}

bool sendRegister() {
  const size_t nameLen = strlen(LOCAL_NAME);
  uint8_t plain[3 + MAX_NAME_LEN + PUBKEY_LEN];
  size_t plainLen = 0;
  plain[plainLen++] = TYPE_REGISTER;
  plain[plainLen++] = LOCAL_ID;
  plain[plainLen++] = (uint8_t)nameLen;
  memcpy(plain + plainLen, LOCAL_NAME, nameLen);
  plainLen += nameLen;
  memcpy(plain + plainLen, gLocalPublicKey, PUBKEY_LEN);
  plainLen += PUBKEY_LEN;
  return sendEncryptedPlain(plain, plainLen, "REGISTER");
}

void startRegister() {
  gRegisterPending = true;
  gRegisterAttempts = 1;
  gNextRegisterAttemptMs = millis() + 1200;
  sendRegister();
}

bool sendPresenceUpdate() {
  uint8_t plain[3] = { TYPE_PRESENCE_UPDATE, LOCAL_ID, gDeviceConnected ? 1 : 0 };
  return sendEncryptedPlain(plain, sizeof(plain), "PRESENCE");
}

bool sendDiscoverRequest() {
  uint8_t plain[2] = { TYPE_DISCOVER_REQ, LOCAL_ID };
  return sendEncryptedPlain(plain, sizeof(plain), "DISCOVER");
}

void startDiscover() {
  gDiscoverPending = true;
  gDiscoverAttempts = 0;
  gDiscoverNeedsPresenceRefresh = gDeviceConnected;
  gNextDiscoverAttemptMs = millis();
}

bool sendKeyFetchRequest(uint8_t targetId) {
  uint8_t plain[3] = { TYPE_KEY_FETCH_REQ, LOCAL_ID, targetId };
  return sendEncryptedPlain(plain, sizeof(plain), "KEY_FETCH");
}

bool sendKeyFetchAck(uint8_t peerId) {
  uint8_t plain[3] = { TYPE_KEY_FETCH_ACK, LOCAL_ID, peerId };
  return sendEncryptedPlain(plain, sizeof(plain), "KEY_FETCH_ACK");
}

void startKeyFetch(uint8_t targetId) {
  if (gKeyFetchPending && gPendingKeyFetchId == targetId) {
    return;
  }
  gKeyFetchPending = true;
  gPendingKeyFetchId = targetId;
  gKeyFetchAttempts = 0;
  gNextKeyFetchAttemptMs = millis() + computeKeyFetchRetryDelayMs(0);
  LOGF("Key fetch scheduled peer=%u delay=%lu",
       (unsigned int)targetId,
       computeKeyFetchRetryDelayMs(0));
}

bool buildServerRelayPacket(uint8_t targetId, const uint8_t* relayPacket, uint8_t relayLen, uint8_t* out, size_t& outLen) {
  if (relayPacket == nullptr || relayLen == 0 || relayLen > MAX_PLAIN_LEN) return false;
  uint8_t plain[4 + MAX_PLAIN_LEN];
  plain[0] = TYPE_SERVER_MESSAGE_REQ;
  plain[1] = LOCAL_ID;
  plain[2] = targetId;
  plain[3] = relayLen;
  memcpy(plain + 4, relayPacket, relayLen);
  return encryptPacket(SERVER_KEY, plain, relayLen + 4, out, outLen);
}

void processSecureFrame(uint8_t peerId, uint16_t frameId, uint8_t chunkIndex, uint8_t totalChunks, const uint8_t* payload, uint8_t payloadLen) {
  if (chunkIndex == 0) {
    resetRxAssembly("new secure frame");
    gRxFrameId = frameId;
    gRxExpectedChunks = totalChunks;
    gRxSourcePeerId = peerId;
  }

  if (peerId != gRxSourcePeerId || frameId != gRxFrameId || totalChunks != gRxExpectedChunks || chunkIndex != gRxNextChunk) {
    resetRxAssembly("sequence mismatch");
    return;
  }

  if ((gRxPacketLength + payloadLen) > TRANSPORT_MAX_PACKET_BYTES) {
    resetRxAssembly("rx overflow");
    return;
  }

  memcpy(gRxPacketBuffer + gRxPacketLength, payload, payloadLen);
  gRxPacketLength += payloadLen;
  gRxNextChunk++;

  if (gRxPacketLength >= TRANSPORT_PREFIX_BYTES && gRxExpectedChunks > 0) {
    const size_t expectedLen =
        TRANSPORT_PREFIX_BYTES +
        gRxPacketBuffer[4] +
        ((size_t)gRxPacketBuffer[5] | ((size_t)gRxPacketBuffer[6] << 8));
    if (expectedLen > TRANSPORT_MAX_PACKET_BYTES) {
      resetRxAssembly("packet length overflow");
      return;
    }
    if (gRxNextChunk >= gRxExpectedChunks && gRxPacketLength == expectedLen) {
      LOGF("Secure frame complete peer=%u frameId=%u chunks=%u packetBytes=%u appType=%u",
           (unsigned int)gRxSourcePeerId,
           (unsigned int)gRxFrameId,
           (unsigned int)gRxExpectedChunks,
           (unsigned int)gRxPacketLength,
           (unsigned int)gRxPacketBuffer[3]);
      notifyPhonePeerPacket(gRxSourcePeerId, gRxPacketBuffer, gRxPacketLength);
      resetRxAssembly(nullptr);
    }
  }
}

bool handleIncomingPeerPacket(const uint8_t* packet, size_t len) {
  for (size_t i = 0; i < gPeerCount; i++) {
    if (!gPeers[i].keyKnown) continue;

    uint8_t sessionKey[SESSION_KEY_LEN];
    if (!deriveSessionKey(gPeers[i].publicKey, sessionKey)) continue;

    uint8_t plain[MAX_PLAIN_LEN];
    size_t plainLen = 0;
    if (!decryptPacket(sessionKey, packet, len, plain, plainLen)) continue;
    if (plainLen == 0) continue;

    if (plain[0] == TYPE_SECURE_FRAME && plainLen >= 8 && plain[2] == LOCAL_ID) {
      const uint16_t frameId = (uint16_t)plain[3] | ((uint16_t)plain[4] << 8);
      const uint8_t chunkIndex = plain[5];
      const uint8_t totalChunks = plain[6];
      const uint8_t payloadLen = plain[7];
      if ((size_t)(8 + payloadLen) != plainLen) return true;

      uint8_t ackPlain[6] = { TYPE_DELIVERY_ACK, LOCAL_ID, plain[1], plain[3], plain[4], chunkIndex };
      uint8_t relayPacket[LORA_PACKET_MAX_BYTES];
      size_t relayLen = 0;
      if (encryptPacket(sessionKey, ackPlain, sizeof(ackPlain), relayPacket, relayLen)) {
        transmitPacket(relayPacket, relayLen, "DELIVERY_ACK_DIRECT");
      }

      processSecureFrame(plain[1], frameId, chunkIndex, totalChunks, plain + 8, payloadLen);
      return true;
    }

    if (plain[0] == TYPE_DELIVERY_ACK && plainLen == 6 && plain[2] == LOCAL_ID) {
      const uint16_t frameId = (uint16_t)plain[3] | ((uint16_t)plain[4] << 8);
      const uint8_t chunkIndex = plain[5];
      if (gAwaitingAck.active &&
          gAwaitingAck.peerId == plain[1] &&
          gAwaitingAck.frameId == frameId &&
          gAwaitingAck.chunkIndex == chunkIndex) {
        VLOGF("Delivery ACK peer=%u frameId=%u chunk=%u", (unsigned int)plain[1], (unsigned int)frameId, (unsigned int)chunkIndex);
        gAwaitingAck.active = false;
      }
      return true;
    }
  }
  return false;
}

void handleIncomingServerPacket(const uint8_t* packet, size_t len) {
  uint8_t plain[MAX_PLAIN_LEN];
  size_t plainLen = 0;
  if (!decryptPacket(SERVER_KEY, packet, len, plain, plainLen)) {
    if (!handleIncomingPeerPacket(packet, len)) {
      LOGF("LoRa packet received bytes=%u but neither server nor peer decrypt succeeded", (unsigned int)len);
    }
    return;
  }
  if (plainLen == 0) return;

  const uint8_t type = plain[0];
  VLOGF("Server packet received type=%u bytes=%u", (unsigned int)type, (unsigned int)len);
  if (type == TYPE_REGISTER_ACK && plainLen == 2 && plain[1] == LOCAL_ID) {
    gRegisterPending = false;
    gRegisterAttempts = 0;
    LOGI("Register ACK received from server");
    if (gDeviceConnected) {
      gPresenceDirty = true;
    }
    return;
  }

  if (type == TYPE_DISCOVER_ITEM && plainLen >= 5 && plain[1] == LOCAL_ID) {
    const uint8_t peerId = plain[2];
    const uint8_t flags = plain[3];
    const uint8_t nameLen = plain[4];
    if ((size_t)(5 + nameLen) != plainLen) return;
    char name[MAX_NAME_LEN + 1];
    memset(name, 0, sizeof(name));
    memcpy(name, plain + 5, nameLen > MAX_NAME_LEN ? MAX_NAME_LEN : nameLen);
    int idx = ensurePeer(peerId, name);
    if (idx >= 0) {
      gPeers[idx].attached = (flags & 0x01) != 0;
      sendPeerItemToPhone(gPeers[idx], gSelectedPeerId == peerId);
    }
    return;
  }

  if (type == TYPE_DISCOVER_DONE && plainLen == 3 && plain[1] == LOCAL_ID) {
    gDiscoverPending = false;
    gDiscoverAttempts = 0;
    sendPeerDoneToPhone(plain[2]);
    return;
  }

  if (type == TYPE_KEY_FETCH_RESP && plainLen >= (size_t)(4 + PUBKEY_LEN) && plain[1] == LOCAL_ID) {
    const uint8_t peerId = plain[2];
    const uint8_t nameLen = plain[3];
    if ((size_t)(4 + nameLen + PUBKEY_LEN) != plainLen) return;
    char name[MAX_NAME_LEN + 1];
    memset(name, 0, sizeof(name));
    memcpy(name, plain + 4, nameLen > MAX_NAME_LEN ? MAX_NAME_LEN : nameLen);
    int idx = ensurePeer(peerId, name);
    if (idx >= 0) {
      memcpy(gPeers[idx].publicKey, plain + 4 + nameLen, PUBKEY_LEN);
      gPeers[idx].keyKnown = true;
      saveStoredPeer(peerId, gPeers[idx].publicKey, gPeers[idx].name);
      if (gPendingKeyFetchId == peerId) {
        gKeyFetchPending = false;
        gKeyFetchAttempts = 0;
        gPendingKeyFetchId = 0;
        LOGF("Peer key stored in NVS peer=%u", (unsigned int)peerId);
      }
      sendKeyFetchAck(peerId);
      LOGF("Peer key ready peer=%u name=%s", (unsigned int)peerId, gPeers[idx].name);
      if (gPendingSelectPeerId == peerId) {
        gSelectedPeerId = peerId;
        gPendingSelectPeerId = 0;
        sendSelectPeerResponseToPhone(peerId, true);
        sendStatusToPhone();
      } else if (gSelectedPeerId == 0) {
        gSelectedPeerId = peerId;
        sendStatusToPhone();
      }
    }
    return;
  }
}

void processReceivedPacket(const uint8_t* data, size_t len) {
  if (data == nullptr || len == 0) return;
  gLastRxMs = millis();
  handleIncomingServerPacket(data, len);
}

void pumpRadio() {
  uint8_t packet[LORA_PACKET_MAX_BYTES];
  memset(packet, 0, sizeof(packet));
  const int state = radio.receive(packet, sizeof(packet));
  if (state == RADIOLIB_ERR_RX_TIMEOUT) return;
  if (state < 0) {
    VLOGF("LoRa receive failed: %d", state);
    return;
  }

  const size_t len = (size_t)radio.getPacketLength();
  if (len > 0 && len <= LORA_PACKET_MAX_BYTES) {
    VLOGF("LoRa packet captured bytes=%u", (unsigned int)len);
    processReceivedPacket(packet, len);
  }
}

bool sendFrameWithAck(uint8_t peerId, uint16_t frameId, uint8_t chunkIndex, const uint8_t* packet, size_t packetLen) {
  for (uint8_t retry = 0; retry <= LORA_ACK_MAX_RETRIES; retry++) {
    gAwaitingAck.active = true;
    gAwaitingAck.peerId = peerId;
    gAwaitingAck.frameId = frameId;
    gAwaitingAck.chunkIndex = chunkIndex;

    if (!transmitPacket(packet, packetLen, "SECURE_FRAME")) {
      gAwaitingAck.active = false;
      continue;
    }

    const unsigned long deadline = millis() + LORA_ACK_TIMEOUT_MS;
    while (millis() < deadline) {
      pumpRadio();
      if (!gAwaitingAck.active) {
        delay(30);
        return true;
      }
      delay(4);
    }

    if (retry < LORA_ACK_MAX_RETRIES) {
      LOGF("ACK timeout frameId=%u chunk=%u retry=%u",
           (unsigned int)frameId,
           (unsigned int)chunkIndex,
           (unsigned int)(retry + 1));
      const unsigned long retryBackoffMs = 90UL + ((unsigned long)(retry + 1) * 70UL) + ((unsigned long)LOCAL_ID * 25UL);
      delay(retryBackoffMs);
    }
  }

  gAwaitingAck.active = false;
  LOGF("Delivery failed frameId=%u chunk=%u after %u retries",
       (unsigned int)frameId,
       (unsigned int)chunkIndex,
       (unsigned int)LORA_ACK_MAX_RETRIES);
  return false;
}

bool sendTransportToPeer(uint8_t peerId, const uint8_t* transportPacket, size_t transportLen) {
  int idx = findPeerIndex(peerId);
  if (idx < 0 || !gPeers[idx].keyKnown) return false;

  uint8_t sessionKey[SESSION_KEY_LEN];
  if (!deriveSessionKey(gPeers[idx].publicKey, sessionKey)) return false;

  const uint8_t totalChunks =
      (uint8_t)((transportLen + SECURE_FRAME_PAYLOAD_BYTES - 1) / SECURE_FRAME_PAYLOAD_BYTES);
  const uint16_t frameId = gNextSecureFrameId++;
  const uint8_t transportType = transportLen >= 4 ? transportPacket[3] : 0;
  LOGF("Queue transport packet type=%u bytes=%u chunks=%u frameId=%u",
       (unsigned int)transportType,
       (unsigned int)transportLen,
       (unsigned int)totalChunks,
       (unsigned int)frameId);

  if (isAckStyleTransportType(transportType)) {
    const unsigned long holdMs = APP_ACK_ROUTE_DELAY_MS + ((unsigned long)LOCAL_ID * 35UL);
    LOGF("ACK-style transport delay type=%u holdMs=%lu", (unsigned int)transportType, holdMs);
    const unsigned long untilMs = millis() + holdMs;
    while ((long)(untilMs - millis()) > 0) {
      pumpRadio();
      delay(4);
    }
  }

  for (uint8_t chunkIndex = 0; chunkIndex < totalChunks; chunkIndex++) {
    const size_t offset = (size_t)chunkIndex * SECURE_FRAME_PAYLOAD_BYTES;
    const size_t remaining = transportLen - offset;
    const uint8_t chunkLen = (uint8_t)(remaining > SECURE_FRAME_PAYLOAD_BYTES ? SECURE_FRAME_PAYLOAD_BYTES : remaining);

    uint8_t securePlain[8 + SECURE_FRAME_PAYLOAD_BYTES];
    size_t secureLen = 0;
    securePlain[secureLen++] = TYPE_SECURE_FRAME;
    securePlain[secureLen++] = LOCAL_ID;
    securePlain[secureLen++] = peerId;
    securePlain[secureLen++] = frameId & 0xFF;
    securePlain[secureLen++] = (frameId >> 8) & 0xFF;
    securePlain[secureLen++] = chunkIndex;
    securePlain[secureLen++] = totalChunks;
    securePlain[secureLen++] = chunkLen;
    memcpy(securePlain + secureLen, transportPacket + offset, chunkLen);
    secureLen += chunkLen;

    uint8_t relayPacket[LORA_PACKET_MAX_BYTES];
    size_t relayLen = 0;
    if (!encryptPacket(sessionKey, securePlain, secureLen, relayPacket, relayLen)) return false;
    if (!sendFrameWithAck(peerId, frameId, chunkIndex, relayPacket, relayLen)) return false;
  }

  return true;
}

void processBleTransportPacket(const uint8_t* packet, size_t packetLen) {
  if (packet == nullptr || packetLen < TRANSPORT_PREFIX_BYTES) return;
  const uint8_t type = packet[3];
  const uint8_t headerLen = packet[4];
  const uint16_t payloadLen = (uint16_t)packet[5] | ((uint16_t)packet[6] << 8);
  const size_t expectedLen = TRANSPORT_PREFIX_BYTES + headerLen + payloadLen;
  LOGF("BLE transport packet rx type=%u bytes=%u header=%u payload=%u",
       (unsigned int)type,
       (unsigned int)packetLen,
       (unsigned int)headerLen,
       (unsigned int)payloadLen);
  if (expectedLen != packetLen) return;

  if (type == APP_DISCOVER_REQ) {
    for (size_t i = 0; i < gPeerCount; i++) gPeers[i].attached = false;
    startDiscover();
    return;
  }

  if (type == APP_SELECT_PEER_REQ && headerLen >= 1) {
    const uint8_t peerId = packet[TRANSPORT_PREFIX_BYTES];
    int idx = ensurePeer(peerId, nullptr);
    if (idx < 0) return;
    gPendingSelectPeerId = peerId;
    gSelectedPeerId = 0;
    LOGF("Peer select requested peer=%u, refreshing key from server", (unsigned int)peerId);
    startKeyFetch(peerId);
    return;
  }

  if (gSelectedPeerId == 0) {
    LOGF("BLE transport ignored: no peer selected type=%u", (unsigned int)type);
    sendStatusToPhone();
    return;
  }

  LOGF("BLE transport forwarding type=%u targetPeer=%u bytes=%u",
       (unsigned int)type,
       (unsigned int)gSelectedPeerId,
       (unsigned int)packetLen);
  if (sendTransportToPeer(gSelectedPeerId, packet, packetLen)) {
    VLOGF("BLE transport accepted type=%u bytes=%u", (unsigned int)type, (unsigned int)packetLen);
  } else {
    LOGF("BLE transport failed type=%u bytes=%u", (unsigned int)type, (unsigned int)packetLen);
  }
}

void queueBleTransportPacket(const uint8_t* packet, size_t packetLen) {
  if (packet == nullptr || packetLen == 0 || packetLen > BLE_PACKET_BUFFER_BYTES) return;
  if (gPendingBleTransportCount >= BLE_PENDING_QUEUE_DEPTH) {
    LOGI("BLE transport dropped: pending queue full");
    return;
  }
  memcpy(gPendingBleTransportPackets[gPendingBleTransportTail], packet, packetLen);
  gPendingBleTransportLengths[gPendingBleTransportTail] = packetLen;
  gPendingBleTransportTail = (uint8_t)((gPendingBleTransportTail + 1) % BLE_PENDING_QUEUE_DEPTH);
  gPendingBleTransportCount++;
}

void processBleByte(uint8_t byteValue) {
  if (gBlePacketLength == 0) {
    if (byteValue != TRANSPORT_MAGIC_LO) return;
    gBlePacketBuffer[gBlePacketLength++] = byteValue;
    return;
  }

  if (gBlePacketLength == 1) {
    if (byteValue == TRANSPORT_MAGIC_HI) {
      gBlePacketBuffer[gBlePacketLength++] = byteValue;
      return;
    }
    resetBlePacketAssembly();
    if (byteValue == TRANSPORT_MAGIC_LO) {
      gBlePacketBuffer[gBlePacketLength++] = byteValue;
    }
    return;
  }

  if (gBlePacketLength >= BLE_PACKET_BUFFER_BYTES) {
    resetBlePacketAssembly();
    return;
  }

  gBlePacketBuffer[gBlePacketLength++] = byteValue;
  if (gBlePacketLength == 7) {
    gBlePacketExpected =
        TRANSPORT_PREFIX_BYTES +
        gBlePacketBuffer[4] +
        ((size_t)gBlePacketBuffer[5] | ((size_t)gBlePacketBuffer[6] << 8));
    if (gBlePacketExpected > BLE_PACKET_BUFFER_BYTES || gBlePacketExpected < TRANSPORT_PREFIX_BYTES) {
      resetBlePacketAssembly();
    }
    return;
  }

  if (gBlePacketExpected > 0 && gBlePacketLength == gBlePacketExpected) {
    LOGF("BLE transport assembled bytes=%u type=%u",
         (unsigned int)gBlePacketLength,
         (unsigned int)gBlePacketBuffer[3]);
    queueBleTransportPacket(gBlePacketBuffer, gBlePacketLength);
    resetBlePacketAssembly();
  }
}

class TransportCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* characteristic) override {
    std::string value = characteristic->getValue();
    if (value.empty()) return;
    LOGF("BLE onWrite bytes=%u", (unsigned int)value.size());
    for (size_t i = 0; i < value.size(); i++) {
      processBleByte((uint8_t)value[i]);
    }
  }
};

class GatewayCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer* server) override {
    gDeviceConnected = true;
    gPresenceDirty = true;
    LOGI("BLE client connected");
    sendMediaReadyToPhone();
  }

  void onDisconnect(BLEServer* server) override {
    gDeviceConnected = false;
    gPresenceDirty = true;
    LOGI("BLE client disconnected");
    server->getAdvertising()->start();
  }
};

void setupBle() {
  BLEDevice::init(DEVICE_NAME);
  BLEServer* server = BLEDevice::createServer();
  server->setCallbacks(new GatewayCallbacks());

  BLEService* service = server->createService(BLE_SERVICE_UUID);
  gTransportChar = service->createCharacteristic(
    BLE_CHARACTERISTIC_UUID,
    BLECharacteristic::PROPERTY_WRITE |
    BLECharacteristic::PROPERTY_WRITE_NR |
    BLECharacteristic::PROPERTY_NOTIFY
  );
  gTransportChar->setCallbacks(new TransportCallbacks());
  gTransportChar->addDescriptor(new BLE2902());
  service->start();
  server->getAdvertising()->start();
}

void setupRadio() {
  SPI.begin(LORA_SCK, LORA_MISO, LORA_MOSI, LORA_NSS);

  const int state = radio.begin(
    LORA_FREQ_MHZ,
    LORA_BW_KHZ,
    LORA_SF,
    LORA_CR,
    LORA_SYNCWORD,
    LORA_POWER_DBM,
    LORA_PREAMBLE
  );
  if (state != RADIOLIB_ERR_NONE) {
    LOGF("Radio init failed: %d", state);
    while (true) delay(1000);
  }
}

void secureGatewaySetup() {
  Serial.begin(115200);
  delay(1000);
  LOGF("%s secure gateway boot", DEVICE_NAME);

  if (!loadOrCreateIdentity()) {
    LOGI("Identity init failed");
    while (true) delay(1000);
  }
  gIdentityReady = true;
  loadStoredPeers();
  setupRadio();
  setupBle();
  startRegister();
}

void secureGatewayLoop() {
  pumpRadio();

  if (gPendingBleTransportCount > 0) {
    const uint8_t queueIndex = gPendingBleTransportHead;
    const size_t packetLen = gPendingBleTransportLengths[queueIndex];
    gPendingBleTransportHead = (uint8_t)((gPendingBleTransportHead + 1) % BLE_PENDING_QUEUE_DEPTH);
    gPendingBleTransportCount--;
    processBleTransportPacket(gPendingBleTransportPackets[queueIndex], packetLen);
    gPendingBleTransportLengths[queueIndex] = 0;
    sendMediaReadyToPhone();
  }

  if (gPresenceDirty) {
    gPresenceDirty = false;
    sendPresenceUpdate();
    sendStatusToPhone();
    sendMediaReadyToPhone();
  }

  if (gRegisterPending && millis() >= gNextRegisterAttemptMs) {
    if (gRegisterAttempts < 5) {
      gRegisterAttempts++;
      gNextRegisterAttemptMs = millis() + 1200;
      sendRegister();
    } else {
      gRegisterPending = false;
      LOGI("Registration timeout");
    }
  }

  if (gKeyFetchPending && millis() >= gNextKeyFetchAttemptMs) {
    if (gKeyFetchAttempts < 5) {
      gKeyFetchAttempts++;
      gNextKeyFetchAttemptMs = millis() + computeKeyFetchRetryDelayMs(gKeyFetchAttempts);
      sendKeyFetchRequest(gPendingKeyFetchId);
      LOGF("Key fetch attempt=%u peer=%u nextDelay=%lu",
           (unsigned int)gKeyFetchAttempts,
           (unsigned int)gPendingKeyFetchId,
           computeKeyFetchRetryDelayMs(gKeyFetchAttempts));
    } else {
      gKeyFetchPending = false;
      if (gPendingSelectPeerId != 0) {
        sendSelectPeerResponseToPhone(gPendingSelectPeerId, false);
      }
      gPendingSelectPeerId = 0;
      gPendingKeyFetchId = 0;
      LOGI("Key fetch timeout");
    }
  }

  if (gDiscoverPending && millis() >= gNextDiscoverAttemptMs) {
    if (gRegisterPending) {
      gNextDiscoverAttemptMs = millis() + 300;
    } else if (gDiscoverNeedsPresenceRefresh) {
      gDiscoverNeedsPresenceRefresh = false;
      sendPresenceUpdate();
      gNextDiscoverAttemptMs = millis() + 220;
    } else if (gDiscoverAttempts < 5) {
      gDiscoverAttempts++;
      gNextDiscoverAttemptMs = millis() + 1000;
      sendDiscoverRequest();
    } else {
      gDiscoverPending = false;
      LOGI("Discover timeout");
      sendPeerDoneToPhone(0);
    }
  }

  delay(2);
}

void setup() {
  secureGatewaySetup();
}

void loop() {
  secureGatewayLoop();
}
