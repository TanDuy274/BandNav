# BLE (`FE95`) connection and `vela-v5` authentication spec (based on BandBox)

> This document compiles the protocol specification from the source code and documentation of **BandBox** (`https://github.com/Lin-0226-github/BandBox`, commit `8f189df` dated `2026-10-31`) to support step 3 in [docs/dev-notes.md](dev-notes.md#L22-L23) for `ios-app/` targeting the **Xiaomi Smart Band 10** (`miwear.watch.o66gl`).

---

## 1. Overview & relationship to the project

Recent Xiaomi Vela devices (Band 9 and Watch S3 onwards) support the same framing protocol and **`vela-v5`** authentication over both transport channels:
- **BLE GATT (service `FE95`)**: the only channel available to a third-party iOS app (because the SPP RFCOMM ch5 channel requires an MFi certificate).
- **SPP RFCOMM ch5**: the main data channel on Android/desktop; it uses the same `A5 A5` frame format and Protobuf messages as BLE.

References: [PROTOCOL.md](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L6-L13), [README.md](https://github.com/Lin-0226-github/BandBox/blob/8f189df/README.md#L11-L18), [BLETransport.swift](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L5-L12).

### Input data from Mi Fitness iOS
According to [docs/findings.md](findings.md#L8-L14) and [tools/read_band_key.py](../tools/read_band_key.py#L13-L89), the app reads these fields from `manifest.sqlite` (`registerList_sg`):
- `encryptKey`: a string of **32 hex characters** (a 16-byte key; BandBox calls it `AuthKey`).
- `peripheralID`: the device's CoreBluetooth UUID on iOS.
- `model`, `did`, `mac`, `randomMac`.

---

## 2. BLE GATT connection layer (`FE95`, `5e`/`5f`)

### 2.1. Service and Characteristic UUID table

| Component | Full UUID (128-bit) | Short form (16-bit) | Direction / Role | Properties used | BandBox reference |
|---|---|---|---|---|---|
| Service | `0000FE95-0000-1000-8000-00805F9B34FB` | `FE95` | Main Xiaomi Vela communication service | Primary GATT service | [BLETransport.swift#L71](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L71) |
| Write Char (band-side RX) | `0000005E-0000-1000-8000-00805F9B34FB` | `005E` (`5e`) | Phone → Band (write command/data/ACK frames) | `.withResponse` (prefer a characteristic that supports `write` or `writeWithoutResponse`) | [BLETransport.swift#L72,L182,L372-L373](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L72) |
| Notify Char (band-side TX) | `0000005F-0000-1000-8000-00805F9B34FB` | `005F` (`5f`) | Band → Phone (receive response frame notifications) | Enable `notify` (or fall back to `indicate`) through `setNotifyValue(true)` | [BLETransport.swift#L73,L240,L374-L375](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L73) |

### 2.2. Discovery and BLE channel setup sequence (CoreBluetooth)

1. **Wait for Bluetooth to be ready**: wait for `CBCentralManager.state == .poweredOn` ([BLETransport.swift#L209-L225](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L209-L225)).
2. **Find the device**:
   - BandBox scans all devices (`scanForPeripherals(withServices: nil, options: [AllowDuplicatesKey: false])`) and keeps the peripherals that have a name (`peripheral.name` or `CBAdvertisementDataLocalNameKey`), suggesting recognising names that contain `MI BAND`, `XIAOMI`, `REDMI`, `MI WATCH`, `MIBAND`, `MB` ([BLETransport.swift#L54-L58,L104-L110,L284-L299](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L104-L110)).
   - *Note for `ios-app/`*: for a device that already has a `peripheralID` from `registerList_sg`, prefer `retrievePeripherals(withIdentifiers:)` or `retrieveConnectedPeripherals(withServices: [FE95])` before falling back to scanning (see also Section 6).
3. **Connect**: call `central.connect(peripheral, options: nil)` and set `peripheral.delegate` ([BLETransport.swift#L126-L135](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L126-L135)).
4. **Discover Service & Characteristic**:
   - Prefer calling `discoverServices([0000FE95-...])`. If the returned list is empty, fall back to `discoverServices(nil)` ([BLETransport.swift#L227-L234,L327-L347](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L327-L347)).
   - If `FE95` is found, call `discoverCharacteristics(nil, for: fe95Service)` and choose `005E` for writing, `005F` for notify; if the exact UUID is missing, fall back by property (`write`/`writeWithoutResponse` and `notify`/`indicate`) ([BLETransport.swift#L369-L383](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L369-L383)).
   - If `FE95` does not exist (scan-all-services mode), pick the first pair of characteristics in the same service that has both write + notify ([BLETransport.swift#L244-L258](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L244-L258)).
5. **Enable Notification before sending data**:
   - Call `peripheral.setNotifyValue(true, for: txCharacteristic)` and **wait for the `didUpdateNotificationStateFor` callback** to complete without error before sending the first `SessionConfig` packet ([BLETransport.swift#L140,L236-L242,L424-L434](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L236-L242)).
6. **Determine the GATT write size (MTU)**:
   - Query `peripheral.maximumWriteValueLength(for: .withResponse)`. If the value is `<= 0`, default to `20` bytes ([BLETransport.swift#L154-L158](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L154-L158)).
   - The size of one GATT write is clamped to `[20, 512]` bytes: `chunkSize = max(20, min(mtu, 512))` ([BLETransport.swift#L165](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L165)).
   - Each GATT fragment is written in sequence with `.withResponse` and has a **6.0 second** timeout per fragment waiting for `didWriteValueFor` ([BLETransport.swift#L95,L179-L205](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L179-L205)).

---

## 3. Framing, chunking & reassembling data

The protocol is split into **3 distinct layers** from the outside in:
1. **BLE GATT fragmentation layer** (cutting/joining the raw byte array by `MTU` on `5e`/`5f`).
2. **`A5 A5` frame layer** (`MiWearPacket`: packaging each message, with `type`, `seq`, `len`, `crc16`).
3. **`Mass` channel application chunking layer** (used only when sending files/large data over `channel = 2`).

### 3.1. `A5 A5` frame structure (Layer 2)

Every frame sent and received on `5e`/`5f` has a fixed **8-byte** header, with **Little-Endian (LE)** byte order for the 16-bit fields:

| Offset (byte) | Length | Field | Type / Endianness | Value & Meaning | Reference |
|---|---|---|---|---|---|
| `0..1` | 2 B | `magic` | Constant | Always `0xA5, 0xA5` | [MiWearPacket.swift#L7,L60-L61](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L60-L61) |
| `2` | 1 B | `type` | `u8` (masked `& 0x0F`) | `1` = `Ack`, `2` = `SessionConfig`, `3` = `Data` | [MiWearPacket.swift#L21-L25,L62,L108](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L21-L25) |
| `3` | 1 B | `seq` | `u8` (wraps `0..255`) | Frame sequence number (`SessionConfig`=0, `Step1`=0, `Step3`=1, commands after authentication start at `2`; `Ack` keeps the `seq` of the `Data` frame just received) | [MiWearPacket.swift#L63](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L63), [MiWearSession.swift#L93,L161,L169,L206,L394-L398,L408](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L93) |
| `4..5` | 2 B | `len` | `u16 LE` | Length of the `body` in bytes (`0` for `Ack`) | [MiWearPacket.swift#L64-L66,L110](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L64-L66) |
| `6..7` | 2 B | `crc16` | `u16 LE` | **CRC-16/ARC** computed **only over the `body`** (not the 8 header bytes). Reflected polynomial `0xA001`, initial value `0x0000`, xorout `0x0000`. For an empty `body` (`Ack`), CRC = `0x0000`. | [MiWearPacket.swift#L67-L69](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L67-L69), [CRC16.swift#L5-L35](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/CRC16.swift#L5-L35) |
| `8..(8+len-1)` | `len` B | `body` | Bytes | Frame content (see Section 3.2) | [MiWearPacket.swift#L70](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L70) |

### 3.2. `body` structure by `type`

- **`type = 1` (`Ack`)**: empty `body` (`len = 0`). The whole frame is always 8 bytes: `A5 A5 01 <seq> 00 00 00 00` ([MiWearPacket.swift#L74-L76](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L74-L76), [BandBoxTests.swift#L105-L106](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBoxTests/BandBoxTests.swift#L105-L106)).
  - **Mandatory rule**: as soon as a `Data` frame (`type = 3`) is received, the receiver **must immediately send back an `Ack`** with the same `seq` (BandBox puts the `Ack` at the front of the write queue with `priority = true`), otherwise the band stops advancing the protocol ([MiWearSession.swift#L407-L408](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L407-L408), [PROTOCOL.md#L28,L88](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L28)).
- **`type = 2` (`SessionConfig`)**: the `body` is a constant 22-byte session configuration string (see Step 0 in Section 5.1).
- **`type = 3` (`Data`)**: the `body` is a 2-byte header followed by the `payload` ([MiWearPacket.swift#L27-L42,L51-L54,L78-L84](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L27-L42)):
  - `body[0]` (`channel`, `u8`): `1` = `Pb` (Protobuf command), `2` = `Mass` (large binary data / files), `3` = `MassVoice`, `4` = `FileSensor`, `5` = `FileFitness`, `6` = `OTA`, `7` = `Network`, `8` = `Lyra`, `9` = `FileResearch`.
  - `body[1]` (`opcode`, `u8`): `1` = `Plain` (not encrypted), `2` = `Encrypted` (AES-128-CTR encrypted).
  - `body[2...]` (`payload`): Protobuf data (on `Pb`) or a data chunk (on `Mass`), in plaintext or ciphertext depending on `opcode`.

### 3.3. Chunking (TX) & reassembly (RX) at the BLE GATT layer

- **Sending direction (TX — `5e`)**:
  - The `MiWearSession` class keeps a sequential queue (`writeQueue`, writing only one pending `A5 A5` frame at a time) so that the GATT fragments of two different frames are never interleaved ([MiWearSession.swift#L369-L392](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L369-L392)).
  - `BLETransport.write(_:)` adds no BLE fragmentation header of its own; it cuts the bytes of the `A5 A5` frame straight into slices of at most `chunkSize = max(20, min(mtu, 512))` and writes each slice in sequence with `.withResponse`. The band relies on the `len` field in the `A5 A5` header to reassemble ([BLETransport.swift#L162-L177](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L162-L177)).
- **Receiving direction (RX — `5f`)**:
  - One `A5 A5` frame from the band may be split across several `notify` packets on `5f` (for example 20 bytes/packet), or several frames may follow each other back to back.
  - The stream parser (`PacketStreamParser`) appends every received chunk to an internal buffer, then loops ([MiWearPacket.swift#L88-L124](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L88-L124)):
    1. If the number of unread bytes is `< 8`, stop and wait for more data.
    2. Look for the 2 bytes `0xA5 0xA5`; if they do not match at the current position, advance the pointer `i` by `1` byte to regain synchronisation.
    3. Read `type`, `seq`, `len`, `crcGiven`.
    4. If `i + 8 + len > buffer.count` (the `body` is not fully received), stop the loop and keep the unfinished part in `buffer` to join it with the next `notify`.
    5. Once `len` bytes are available, compute `CRC16.arc(body)`. If it equals `crcGiven` → emit a `MiWearPacket` and advance `i += 8 + len`; if the CRC is wrong → skip the leading `0xA5` (`i += 1`) to resynchronise.
    6. Cut the processed bytes off the head of `buffer`.
  - BandBox has no timeout counter of its own at the `PacketStreamParser` layer but uses session-level timeouts (`12s` for the auth steps, `6s` for ordinary commands, `10s` for the approve/upload steps) in `waitForResponse` ([MiWearSession.swift#L172,L208,L228,L423-L439](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L423-L439)).

### 3.4. Application-layer chunking on the `Mass` channel (`channel = 2`)

When sending large binary data (in BandBox this is the `.rpk`/watchface install flow after the `type=20` → `type=22` handshake; it is also an important reference for this project's image/data transfer if it goes through the Mass channel):
- **The container packet before chunking** (`inner`):
  `[0x00 (1B)] [uploadType (1B, default 64)] [md5 (16B)] [fileSize (u32 LE, 4B)] [fileData (N B)] [crc32_ieee (u32 LE, 4B, computed over everything before it)]` ([MiWearSession.swift#L320-L328](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L320-L328), [CRC16.swift#L40-L65](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/CRC16.swift#L40-L65)).
- **Chunking & framing**:
  - Cut `inner` into `total` chunks, each at most `fragmentSize` long (default **`244` bytes** on BLE; if unstable, reduce to `128` bytes) ([SettingsStore.swift#L36-L39,L78](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/SettingsStore.swift#L36-L39), [MiWearSession.swift#L330-L337](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L330-L337)).
  - The payload of each `Mass` frame is: `[totalFragments (u16 LE, 2B)] [fragmentIndex (u16 LE, 2B, numbered from 1)] [fragmentBytes]` ([MiWearSession.swift#L339-L344](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L339-L344), [PROTOCOL.md#L115](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L115)).
  - Sent with `PacketType.data (3)`, `Channel.mass (2)`, **`OpCode.plain (1)`** (no CTR encryption on the Mass channel), `seq` increasing ([MiWearSession.swift#L346](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L346)).
  - **Throttling**: a default pause of **`70 ms`** between two consecutive chunks (can be raised to `150 ms`); sending too fast makes the band silently drop chunks without reporting an error ([MiWearSession.swift#L354-L355](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L354-L355), [PROTOCOL.md#L121](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L121)).

---

## 4. Message format (Protobuf on the `Pb` channel)

The payload on `Channel.pb (1)` is encoded in the standard **Protobuf wire format**:
- Wire types used: `0` = varint, `2` = length-delimited (`bytes`/`string`/submessage), `5` = `fixed32` (4 bytes LE), `1` = `fixed64` (8 bytes LE) ([Protobuf.swift#L6,L24-L62](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/Protobuf.swift#L24-L62)).

### Structure of the messages used in authentication

References: [MiWearCommand.swift#L7-L71,L120-L133](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L7-L71), [PROTOCOL.md#L42-L86](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L42-L86).

1. **`Command` (the root message)**:
   - Field `1` (`varint`): `type` (`1` = `Account`, `2` = `System`, `20` = `Rpk`, `22` = `DataUpload`, `101` = `Generic`).
   - Field `2` (`varint`): `subtype` (`26` for Step 1, `27` for Step 3).
   - Field `3` (`bytes` / submessage): `auth` (`Auth`).
   - Field `22` (`bytes`): `rpkMessage`; Field `24` (`bytes`): `dataUpload`; Field `100` (`varint`): `status`.

2. **`Auth` (inside `Command.field3`)**:
   - Field `30` (`bytes` / submessage, 2-byte tag `0xF2 0x01`): `phoneNonce` (`PhoneNonce`).
   - Field `31` (`bytes` / submessage): `watchNonce` (`WatchNonce`).
   - Field `32` (`bytes` / submessage): `authStep3` (`AuthStep3`).

3. **The sub-messages of `Auth`**:
   - `PhoneNonce`: Field `1` (`bytes`) = `nonce` (16 bytes).
   - `WatchNonce`: Field `1` (`bytes`) = `nonce` (16 bytes); Field `2` (`bytes`) = `hmac` (32 bytes).
   - `AuthStep3`: Field `1` (`bytes`) = `encryptedNonces` (32 bytes); Field `2` (`bytes`) = `encryptedDeviceInfo` (AES-128-CCM ciphertext + 4-byte tag).

4. **`AuthDeviceInfo` (the plaintext before encryption in Step 3)**:
   - Field `1` (`varint`): `0`: **the value `0` must be written explicitly** (`0x08 0x00`), it must not be skipped as proto3 defaults would ([MiWearCommand.swift#L52](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L52), [PROTOCOL.md#L80](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L80)).
   - Field `2` (`fixed32`, wire type `5`): an IEEE 754 `Float` (32-bit LE), default **`36.0`** (`0x00 0x00 0x10 0x42`, tag `0x15`). **Warning**: if encoded as a `varint` the band will refuse ([MiWearCommand.swift#L49,L53](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L49), [Protobuf.swift#L56-L62](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/Protobuf.swift#L56-L62)).
   - Field `3` (`string`): `deviceModel`, for example `"iPhone"` (or an Android model code such as `"PLZ110"` to turn on Android emulation mode) ([SettingsStore.swift#L22,L75,L85-L90](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/SettingsStore.swift#L85-L90)).
   - Field `4` (`varint`): `capability`, default `25171686` ([MiWearCommand.swift#L55](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L55), [SettingsStore.swift#L77](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/SettingsStore.swift#L77)).
   - Field `5` (`string`): `region`, default `"CN"` in BandBox ([MiWearCommand.swift#L56](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L56), [SettingsStore.swift#L76](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/SettingsStore.swift#L76)).

---

## 5. The `vela-v5` authentication procedure, step by step

### 5.1. Overall sequence diagram

```mermaid
sequenceDiagram
    participant P as iPhone (CoreBluetooth)
    participant B as Band (Service FE95)

    P->>B: GATT Connect + Discover FE95 (5e / 5f)
    P->>B: setNotifyValue(true) on 5f (wait for the callback)
    Note over P,B: Step 0: SessionConfig
    P->>B: [5e] Frame type=2, seq=0, body=01010300...1027 (not encrypted)
    Note over P: Wait 300 ms

    Note over P,B: Step 1: Nonce exchange
    P->>B: [5e] Frame type=3, seq=0, ch=1(Pb), op=1(Plain): Command{1,26, phoneNonce(16B)}
    B-->>P: [5f] Frame type=3, seq=s_w1, ch=1(Pb), op=1(Plain): Command{1,26, watchNonce(16B), hmac(32B)}
    P->>B: [5e] Frame type=1(Ack), seq=s_w1, len=0

    Note over P: Step 2: Key derivation (HMAC-SHA256 + HKDF) & check the Watch HMAC

    Note over P,B: Step 3: Phone-side authentication + send DeviceInfo (AES-CCM)
    P->>B: [5e] Frame type=3, seq=1, ch=1(Pb), op=1(Plain): Command{1,27, encryptedNonces(32B), encryptedDeviceInfo(CCM)}
    B-->>P: [5f] Frame type=3, seq=s_w2, ch=1(Pb), op=1(Plain): Command{1,27} (DeviceConfirm)
    P->>B: [5e] Frame type=1(Ack), seq=s_w2, len=0

    Note over P,B: Step 4: Authenticated session (seq >= 2)
    P->>B: [5e] Frame type=3, seq=2+, ch=1(Pb), op=2(Encrypted): AES-128-CTR(encKey, iv=encKey)
    B-->>P: [5f] Frame type=3, seq=s_w3, ch=1(Pb), op=2(Encrypted): AES-128-CTR(decKey, iv=decKey)
    P->>B: [5e] Frame type=1(Ack), seq=s_w3, len=0
```

---

### 5.2. Preparing the `encryptKey` (32 hex characters)

- The `encryptKey` string of 32 hex characters (`[0-9a-fA-F]`, case-insensitive) is decoded into **16 binary bytes** in big-endian order for each pair of hex characters (no byte swapping). If there is a `0x` prefix, whitespace or `-`, remove them before checking that the length is even and decoding ([Data+Extensions.swift#L10-L26](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/Data+Extensions.swift#L10-L26), [SettingsStore.swift#L53-L57](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/SettingsStore.swift#L53-L57)).
- In this document the decoded 16-byte array is written as `authKey`.

---

### 5.3. Details of each send / receive step

#### Step 0 — Send `SessionConfig`
> Updated 2026-12-17: this frame is exactly the **L1StartReq** (see Section 8.3); the test app now waits for L1StartRsp before sending Step 1.

- **Direction**: Phone → Band on characteristic `5e`.
- **Frame**: `PacketType.sessionConfig (2)`, `seq = 0`, `len = 22` (`0x16 0x00`), `crc16 = 0x4D1D` (LE: `1d 4d`).
- **Fixed body (22 bytes hex)**: `0101030001000002020000fc03020020000402001027`. <!-- test-vector: public frame constant -->
- **Whole 30-byte frame in hex**: `a5a5020016001d4d0101030001000002020000fc03020020000402001027`. <!-- test-vector: public frame constant -->
- **Handling after sending**: pause **300 ms** before sending Step 1; do not wait for a separate response packet to `SessionConfig`.
- **Warning**: **Do not** send the old hello packet that begins with `BA DC FE`; a Vela device will disconnect immediately.
- Reference: [MiWearSession.swift#L109,L159-L164](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L159-L164), [PROTOCOL.md#L31-L37](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L31-L37).

#### Step 1 — Send `Auth Step 1` (`PhoneNonce`) and receive `WatchNonce`
1. **Generate `phoneNonce`**:
   - Length: **16 random bytes** ([MiWearSession.swift#L167](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L167)). BandBox uses `UInt8.random(in: 0...255)` for each byte; a real iOS app should use `SecRandomCopyBytes` to guarantee cryptographic randomness.
2. **Packet sent (Phone → Band on `5e`)**:
   - Protobuf payload: `Command{ type(1) = 1, subtype(2) = 26, auth(3){ phoneNonce(30){ nonce(1) = phoneNonce } } }`.
   - `A5 A5` frame: `type = 3 (Data)`, `seq = 0`, `channel = 1 (Pb)`, `opcode = 1 (Plain)`.
   - Reference: [MiWearCommand.swift#L38-L47](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L38-L47), [MiWearSession.swift#L167-L169](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L167-L169), [BandBoxTests.swift#L108-L111,L161-L168](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBoxTests/BandBoxTests.swift#L161-L168).
3. **Packet received (Band → Phone on `5f`, 12 second timeout)**:
   - `A5 A5` frame: `type = 3 (Data)`, `seq = s_w1`, `channel = 1 (Pb)`, `opcode = 1 (Plain)`.
   - As soon as the frame is parsed validly, immediately send back **`Ack(seq = s_w1)`** on `5e` ([MiWearSession.swift#L408](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L408)).
   - Protobuf payload: `Command{ type(1) = 1, [subtype(2) = 26], auth(3){ watchNonce(31){ nonce(1) = watchNonce (16B), hmac(2) = watchHmac (32B) } } }` ([MiWearSession.swift#L172-L178](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L172-L178), [MiWearCommand.swift#L126-L133](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L126-L133)).
   - Check that `watchNonce` (16 bytes) and `watchHmac` (32 bytes) exist; if missing → `noWatchNonce` error.

#### Step 2 — Derive the session keys (HMAC-SHA256 + HKDF-Expand) and authenticate the band
References: [MiWearCrypto.swift#L21-L76](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCrypto.swift#L21-L76), [MiWearSession.swift#L180-L191](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L180-L191), [BandBoxTests.swift#L16-L80](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBoxTests/BandBoxTests.swift#L59-L80).

1. **Compute the intermediate key (PRK) with HMAC-SHA256**:
   - Concatenate the 2 nonces in the order **Phone first, Watch second**:
     `initKey = phoneNonce || watchNonce` (32 bytes).
   - Compute `hmacKey = HMAC-SHA256(key = initKey, message = authKey)` (32 bytes).
   - **Extremely important note**: `initKey` (`phoneNonce || watchNonce`) is the **HMAC key (`key`)**, while `authKey` (the 16 bytes from `encryptKey`) is the **message (`message`)**, the reverse of what intuition suggests ([MiWearCrypto.swift#L46,L50-L53](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCrypto.swift#L46)).
2. **Expand the key with HKDF-Expand (RFC 5869, SHA-256 hash)**:
   - Do not run a separate `HKDF-Extract` step because `hmacKey` (32 bytes) is already the `PRK`.
   - Parameters: `PRK = hmacKey`, `info = UTF8("miwear-auth")` (11 bytes: `6d 69 77 65 61 72 2d 61 75 74 68`), output length `L = 64` bytes.
   - RFC 5869 iteration formula:
     - `T(1) = HMAC-SHA256(key = hmacKey, msg = "miwear-auth" || 0x01)` (32 bytes)
     - `T(2) = HMAC-SHA256(key = hmacKey, msg = T(1) || "miwear-auth" || 0x02)` (32 bytes)
     - `OKM = T(1) || T(2)` (64 bytes).
3. **Split the `OKM` array into session keys and base nonces**:
   - `OKM[0..15]` (16 bytes) → **`decKey`**: the key for decrypting Band → Phone data.
   - `OKM[16..31]` (16 bytes) → **`encKey`**: the key for encrypting Phone → Band data (also used for AES-CCM in Step 3).
   - `OKM[32..35]` (4 bytes) → **`decNonce`**: the band-side nonce prefix (4 bytes).
   - `OKM[36..39]` (4 bytes) → **`encNonce`**: the phone-side nonce prefix (4 bytes, used for AES-CCM in Step 3).
   - `OKM[40..63]` (the remaining 24 bytes) are not used in BandBox.
4. **Verify the band's HMAC signature (`watchHmac`)**:
   - Concatenate the 2 nonces in the order **Watch first, Phone second**: `msg_w = watchNonce || phoneNonce` (32 bytes).
   - Compute `expectedWatchHmac = HMAC-SHA256(key = decKey, message = watchNonce || phoneNonce)` (32 bytes).
   - Compare `expectedWatchHmac == watchHmac`. If different → `hmacMismatch` (wrong `encryptKey` or the device does not use `vela-v5`), drop the connection at once.

#### Step 3 — Send `Auth Step 3` (`AuthStep3`) and receive `DeviceConfirm`
References: [MiWearCrypto.swift#L78-L84,L110-L170](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCrypto.swift#L78-L84), [MiWearCommand.swift#L50-L71](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L50-L71), [MiWearSession.swift#L193-L212](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L193-L212), [BandBoxTests.swift#L93-L100,L170-L178](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBoxTests/BandBoxTests.swift#L93-L100).

1. **Compute the phone's proof of authentication (`encryptedNonces`)**:
   - Concatenate the 2 nonces in the order **Phone first, Watch second**: `msg_p = phoneNonce || watchNonce` (32 bytes, the **reverse order** of the `watchHmac` check).
   - `encryptedNonces = HMAC-SHA256(key = encKey, message = phoneNonce || watchNonce)` (32 bytes).
2. **Encrypt `AuthDeviceInfo` with AES-128-CCM**:
   - The `plaintext` = the Protobuf of `AuthDeviceInfo` (see Section 4, item 4).
   - Key: `encKey` (16 bytes).
   - 12-byte nonce: `nonce12 = encNonce (4 bytes) || 0x00000000 (4 bytes) || 0x00000000 (4 bytes)`.
   - CCM parameters (RFC 3610):
     - Nonce length = `12` bytes ⇒ message-length parameter `L = 15 - 12 = 3` bytes (`L - 1 = 2`).
     - `aad` = empty (0 bytes, bit `Adata = 0`).
     - Authentication tag length `tagLength` (`M`) = **`4` bytes** (`(M - 2) / 2 = 1`).
     - Flags byte `B0[0]` = `0x00 | (1 << 3) | 2 = 0x0A`; block `B0 = 0x0A || nonce12 || len_u24_be(plaintext)`.
     - Zero-pad `plaintext` to a multiple of 16 bytes to compute the CBC-MAC `X` (take the first 4 bytes), generate `S0 = AES(encKey, 0x02 || nonce12 || 0x000000)` to compute `tag = X[0..<4] ^ S0[0..<4]`.
     - Encrypt each 16-byte block of `plaintext` with AES-CTR using the counter `Ai = 0x02 || nonce12 || counter_u24_be(i)` starting at `i = 1`.
     - Output `encryptedDeviceInfo = ciphertext || tag` (length = `plaintext.count + 4` bytes).
3. **Packet sent (Phone → Band on `5e`)**:
   - Protobuf payload: `Command{ type(1) = 1, subtype(2) = 27, auth(3){ authStep3(32){ encryptedNonces(1), encryptedDeviceInfo(2) } } }`.
   - `A5 A5` frame: `type = 3 (Data)`, **`seq = 1`**, `channel = 1 (Pb)`, **`opcode = 1 (Plain)`** (the frame itself carries the Plain opcode; the cryptography sits inside the 2 fields of `AuthStep3`).
4. **Packet received (Band → Phone on `5f`, 12 second timeout)**:
   - `A5 A5` frame: `type = 3 (Data)`, `seq = s_w2`, `channel = 1 (Pb)`, `opcode = 1 (Plain)`.
   - The Protobuf payload contains `Command{ type(1) = 1, subtype(2) = 27 }` (`DeviceConfirm`).
   - **Mandatory**: as soon as this frame is received, send **`Ack(seq = s_w2)`** on `5e`; without the `Ack` the band does not finalise the authentication state ([PROTOCOL.md#L88](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L88)).

#### Step 4 — Encrypted communication after authentication completes
References: [MiWearSession.swift#L93,L227-L237,L394-L398,L410-L414](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L227-L237), [MiWearCrypto.swift#L88-L105](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCrypto.swift#L88-L105), [BandBoxTests.swift#L84-L91,L226-L244](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBoxTests/BandBoxTests.swift#L226-L244), [PROTOCOL.md#L90-L91](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L90-L91).

- Every command on `Channel.pb (1)` from `seq = 2` onwards uses **`OpCode.encrypted (2)`**:
  - **Algorithm**: **AES-128-CTR** (128-bit big-endian counter, incremented by 1 from the end of the 16-byte array for each 16-byte block).
  - **Sending direction (Phone → Band)**: `key = encKey` (16B), **`iv = encKey` (16B)**.
  - **Receiving direction (Band → Phone)**: `key = decKey` (16B), **`iv = decKey` (16B)**.
  - **IV/Counter rule**: In BandBox's implementation every packet is encrypted/decrypted independently with the **IV reset to the 16-byte session key itself (`encKey` or `decKey`)**; **neither** `encNonce`/`decNonce` **nor** `seq` is mixed into the IV at the CTR layer (of the two 4-byte prefixes `encNonce`/`decNonce`, only `encNonce` is seen used, in the AES-CCM step of Step 3).
  - The `Channel.mass (2)` channel uses `OpCode.plain (1)` (no CTR encryption).

### 5.4. Reference test vectors (from `BandBoxTests.swift`)

<!-- test-vector -->

You can use the following vector set (cross-checked by BandBox against the Python `cryptography` library) to check the cryptography/framing implementation in Swift before testing on a real device ([BandBoxTests.swift#L16-L112,L161-L178](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBoxTests/BandBoxTests.swift#L16-L112)):

- Fixed inputs:
  - `authKey`: `000102030405060708090a0b0c0d0e0f`
  - `phoneNonce`: `101112131415161718191a1b1c1d1e1f`
  - `watchNonce`: `202122232425262728292a2b2c2d2e2f`
- `deriveKeys` result:
  - `decKey`: `d738074e6570abb50d001db70f497a37`
  - `encKey`: `923e295e02aecb7619a8e1b9f574c988`
  - `decNonce`: `8676d225`
  - `encNonce`: `23869a15`
- HMAC checks:
  - `HMAC(decKey, watchNonce || phoneNonce)` = `17aa8eecac21d9d71cba6ea653d126d77abc2f4d0357f1cce01d433d40e42235`
  - `encryptedNonces = HMAC(encKey, phoneNonce || watchNonce)` = `7e6e4d786282c1af4441b2ed315da93c8ae2c820a72df584d62315d73913a9dc`
- Step 3 CCM (`model="PLZ110"`, `capability=25171686`, `region="CN"`, `screenScale=36.0`):
  - `AuthDeviceInfo` plaintext = `080015000010421a06504c5a31313020e6ad800c2a02434e`
  - `nonce12` = `23869a150000000000000000`
  - `AES-CCM(encKey, nonce12, tag=4B)` = `806dad1c239f04c0437a027abe1c94b6561390eac2b2e7338c933848`

<!-- /test-vector -->

---

## 6. Differences & notes for the Xiaomi Smart Band 10 (`miwear.watch.o66gl`)

### 6.1. Real evidence in BandBox

1. **No dedicated handling branch for `o66gl` in the code**:
   - The whole BandBox source declares no per-model configuration table (`o66`, `o66gl`, `n66`, `miwear.watch.*`) and does not branch the protocol by model.
   - BandBox's confirmed real test environment is the **Xiaomi Smart Band 9 (`N66`, firmware `3.1.32`)** ([PROTOCOL.md#L4,L136](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L4), [README.md#L24](https://github.com/Lin-0226-github/BandBox/blob/8f189df/README.md#L24)).
2. **General classification in the `vela-v5` family for the Band 10**:
   - The BandBox documentation puts the Band 10 (both the regular and the NFC version) in the same `vela-v5` protocol family as the Band 9, REDMI Watch 5/6 and Watch S3/S4/S5: the same `FE95` service (`5e`/`5f`), `A5 A5` framing, 3-step handshake and `Mass` channel ([README.md#L11,L102-L107](https://github.com/Lin-0226-github/BandBox/blob/8f189df/README.md#L11), [GuideView.swift#L66,L73-L76](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Views/GuideView.swift#L66)).

### 6.2. Recorded differences & risks for the Band 10

| Aspect | On Band 9 (`N66`) / BandBox default | With the Band 10 / `miwear.watch.o66gl` & the `miband-research` context | Reference source |
|---|---|---|---|
| **Protobuf field numbers of the system command (`type=2`)** | Verified on `N66` (`FW 3.1.32`) | The BandBox author notes that in theory they share a source but **some command fields may be tuned between generations/firmware**; so `MiWearCommand.parseSystemInfo` must read the fields flexibly. | [PROTOCOL.md#L136](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L136), [MiWearCommand.swift#L185,L210-L254](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L185) |
| **Remembering the old phone / BLE disconnect right after auth** | May happen depending on the device; the Band 9 goes to *Settings → System operations → Connect new phone* | The Band 10 by default **refuses and drops the connection right after authentication** if the old phone has not been unpaired or the *Connect new phone* mode has not been turned on at **`Settings → My Device → Connect new phone`**. In addition, some Vela firmware closes the BLE channel right after auth. | [README.md#L21,L105-L106](https://github.com/Lin-0226-github/BandBox/blob/8f189df/README.md#L105-L106), [GuideView.swift#L26,L57,L75](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Views/GuideView.swift#L75) |
| **International (`o66gl`) vs Domestic (`CN`) edition** | BandBox defaults to `region = "CN"` in `AuthDeviceInfo` | The model `miwear.watch.o66gl` is the **Global** variant (`gl`). A real test is needed to see whether Step 3 accepts `"CN"` or needs the correct region code (e.g. `"GL"` / `"VN"` / the Mi Fitness account's region), and whether the default `capability` value `25171686` is suitable. | [SettingsStore.swift#L76-L77](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/SettingsStore.swift#L76-L77), [docs/findings.md#L4](findings.md#L4) |
| **Android emulation & hidden Quick App** | Reporting `deviceModel = "iPhone"` makes the band **hide the Quick App entry**; emulating `"PLZ110"` shows it again but the connection is dropped very early | `ios-app/` runs on the main iPhone and needs to check this behaviour on `o66gl`: install the quick app using `"iPhone"`, and once navigation data flows to a quick app already open on the band, test whether `o66gl` keeps the BLE connection for long with `"iPhone"`. | [SettingsStore.swift#L20-L24,L85-L90](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/SettingsStore.swift#L20-L24), [SettingsView.swift#L172](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Views/SettingsView.swift#L172) |
| **Running alongside Mi Fitness on the same iPhone** | BandBox assumes **all other band apps (Mi Fitness) are turned off** because it only takes one BLE session | In `miband-research` the band is paired with Mi Fitness on the **same iPhone**. The Band 10 has a `peripheralID` (already in `registerList_sg`) and a `randomMac` that may change: on iOS, while Mi Fitness holds the system BLE connection, the device may not advertise (`scanForPeripherals` does not see it); try `retrievePeripherals(withIdentifiers: [peripheralID])` / `retrieveConnectedPeripherals(withServices: [FE95])` and check the connection contention/yield mechanism (*handover*). | [README.md#L122](https://github.com/Lin-0226-github/BandBox/blob/8f189df/README.md#L122), [docs/findings.md#L13-L14,L26](findings.md#L13-L14) |
| **Per-device key** | One 16-byte `AuthKey` per band | The Band 10's `AuthKey` (`encryptKey`) is not shared with other bands; a wrong key causes an `HMAC` failure right at Step 2. | [AuthKeyGuideView.swift#L66](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Views/AuthKeyGuideView.swift#L66) |
| **Screen parameters & image transfer (jpg/png, no WebP)** | BandBox only installs `.rpk`/`.bin` through `Mass` (`fragmentSize=244`, `throttleMs=70`) | The Band 10 (`o66gl`) quick app screen is **212 × 520** (larger than the Band 9: 192 × 490). If `ios-app/` pushes map images (jpg/png) over BLE, the real `maximumWriteValueLength` of `o66gl` must be measured and `fragmentSize`/`throttleMs` adjusted to avoid silent chunk loss. | [docs/findings.md#L4-L5,L31-L36](findings.md#L4-L5), [SettingsStore.swift#L36-L44](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/SettingsStore.swift#L36-L44) |

---

## 7. Index of reference files in `../ref/BandBox`

| Topic | File & line range | Main content |
|---|---|---|
| Protocol & command overview | [PROTOCOL.md#L1-L139](https://github.com/Lin-0226-github/BandBox/blob/8f189df/PROTOCOL.md#L1-L139) | The `FE95`/`5e`/`5f` channel table, `A5 A5` framing, the 3 auth steps, `SessionConfig`, `Mass`, comparison with AstroBox |
| Band 10 & iOS BLE notes | [README.md#L9-L25,L102-L148](https://github.com/Lin-0226-github/BandBox/blob/8f189df/README.md#L9-L25) | iOS has no SPP/MFi limits, Band 10 notes, error handling table |
| Band 10 NFC & pairing notes | [GuideView.swift#L23-L95](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Views/GuideView.swift#L23-L95) | The *Connect new phone* path on the Band 10, the BLE self-disconnect after auth |
| CoreBluetooth layer (`FE95`, `5e`/`5f`) | [BLETransport.swift#L71-L435](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/BLETransport.swift#L71-L435) | `FE95`/`005E`/`005F` UUIDs, discovery + fallback, `setNotifyValue`, MTU clamp `[20, 512]`, sequential `.withResponse` writes |
| Session state machine & auth flow | [MiWearSession.swift#L91-L450](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Bluetooth/MiWearSession.swift#L91-L450) | `SessionConfig`, `Step1`, HMAC check, `Step3`, CTR after auth, write queue with `Ack` priority, `Mass` chunking & throttle |
| `A5 A5` framing & RX stream reassembly | [MiWearPacket.swift#L21-L124](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearPacket.swift#L21-L124) | `PacketType`, `Channel`, `OpCode`, frame encoding, `PacketStreamParser` syncing on `0xA5 0xA5` + CRC check |
| CRC-16/ARC & CRC-32 | [CRC16.swift#L11-L65](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/CRC16.swift#L11-L65) | The CRC-16/ARC algorithm (`0xA001`) for the `A5 A5` frame `body` and the IEEE CRC-32 for the `Mass` container |
| HMAC-SHA256, HKDF, CTR, CCM | [MiWearCrypto.swift#L17-L206](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCrypto.swift#L17-L206) | `deriveKeys`, `hkdfExpand("miwear-auth", 64)`, `verifyWatchHmac`, `encryptedSigns`, `aesCTR`, `aesCCMEncrypt` |
| AES-128 block cipher | [AES128.swift#L16-L134](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/AES128.swift#L16-L134) | The base ECB block encryption function for CTR and CCM |
| Protobuf & the `Command`/`Auth` messages | [Protobuf.swift#L11-L133](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/Protobuf.swift#L11-L133), [MiWearCommand.swift#L24-L254](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/MiWearCommand.swift#L24-L254) | Wire encoding (`fixed32` for `field2`), the structure of `authStep1`, `authDeviceInfo`, `authStep3`, `parseWatchNonce` |
| Decoding the `encryptKey` hex | [Data+Extensions.swift#L8-L29](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Protocol/Data+Extensions.swift#L8-L29), [AuthKeyExtractor.swift#L15-L64](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/AuthKeyExtractor.swift#L15-L64) | Convert the 32-hex string into 16-byte `Data` |
| Emulation & transport parameters | [SettingsStore.swift#L11-L102](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Services/SettingsStore.swift#L11-L102), [SettingsView.swift#L139-L178](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBox/Views/SettingsView.swift#L139-L178) | `deviceModel`, `region`, `capability`, `fragmentSize`, `throttleMs`, `uploadType` |
| Test vectors | [BandBoxTests.swift#L12-L254](https://github.com/Lin-0226-github/BandBox/blob/8f189df/BandBoxTests/BandBoxTests.swift#L12-L254) | Test vector sets for CRC, AES, HKDF, HMAC, CTR, CCM, frame, protobuf |

---

## 8. Experimental update on the Band 10 (iPhone, 2026-12-17)

The points below DIFFER from or ADD to the sections above, and were verified with the test app `ios-app/BandNavTest` on a real Band 10.
The approach was compared with AstroBox-NG (`ref/AstroBox-NG-Module-Core/src/device/xiaomi/{components/auth.rs, packet/v2/layer1cmd.rs, sar/mod.rs}`
and `AstroBox-NG-Module-Pb/protos/xiaomi/wear_account.proto`); the code in this project is my own.

### 8.1. Characteristics on the Band 10
- **Write (Phone → Band) = `005F`, receive (Band → Phone) = `005E`**, the reverse of the table in Section 2.1 (BandBox). Writing to `005E` gets no answer from the band for Step 1.
- Changing the write characteristic midway (authenticating with `005F` and then writing `005E`) makes the band restart by itself. Enabling notify on both characteristics does no harm (the test app enables both to log).
- `.withoutResponse` writes need a sequential queue driven by `canSendWriteWithoutResponse`/`peripheralIsReady`; an `Ack` goes to the front of the queue but never between the fragments of a frame being written.

### 8.2. Step 3: CompanionDevice must declare iOS
`encryptedDeviceInfo` (Section 4 item 4, Section 5.3 Step 3) is the Protobuf `CompanionDevice`
(`1 device_type` 0=ANDROID 1=IOS 2=VELA 15=OTHER, `2 system_version` float, `3 device_name`, `4 app_capability`, `5 region`, `6 server_prefix`).
- **The form that works on an iPhone**: `device_type=1 (IOS)`, `device_name="BandNav"`, `app_capability=0xFFFFFFFF`, do NOT send `system_version`, do NOT send `region`
  (plaintext hex: `0801 1a07 42616e644e6176 20ffffffff0f`).
- **The old form that broke the session**: `device_type=0 (ANDROID)`, `system_version=36.0`, `device_name="iPhone"`, `capability=25171686`, `region="CN"`: authentication still
  "succeeds" but afterwards the band ignores every frame the iPhone writes, sends no Ack and resends its own frame every 6 s. (The cause of the whole chain of errors on 2026-12-17.)
- The CCM nonce stays the same: `encNonce(4) || 0(8)`; the test vector in Section 5.4 (PLZ110/CN/36.0) is still valid for the builder function with the old parameters.

### 8.3. The Step 3 response and the L1 layer
- **Step 3 response** (`type=1 sub=27`): `WearPacket.field3 = Account`; `Account.field33 = Auth.DeviceConfirm { 1 confirm_result (bool),
  2 device_capability (uint32), 3 device_capability_2 (uint32) }`; `Account.field3 = error_code`. `confirm_result=false` means rejected; `err=0` at the outer layer does not mean accepted.
- **`type=2` frame (L1 CMD)**: payload `[cmd u8]` + TLVs `[key u8][len u16 LE][value]`.
  - `cmd`: `1 L1StartReq`, `2 L1StartRsp`, `3 L1StopReq`, `4 L1StopRsp`.
  - TLV: `1 version(3B)`, `2 mps(u16)`, `3 tx_win(u16)`, `4 send_timeout ms(u16)`, `5 device_type`, `6 device_name`, `7 os_version`.
  - `SessionConfig` in Section 5.3 Step 0 = L1StartReq: `01` + `01 0300 010000` (ver 1.0.0) + `02 0200 00fc` (mps 64512) + `03 0200 2000` (win 32) + `04 0200 1027` (timeout 10000 ms).
  - L1StartRsp uses the same parameters (AstroBox `build_start_cmd`). The format of L1StopReq/L1StopRsp is NOT verified yet: the test app sends `[03]` with no TLV and logs the result.
- **Session reset (instead of turning the iPhone's Bluetooth off/on)**: send L1StartReq, wait for L1StartRsp (resets seq to 0 in both directions), and only then Step 1. On finish: `20/7 status=2`, L1StopReq, wait for L1StopRsp, disconnect GATT.
  If the band sends L1StartReq by itself in the middle of a session (AstroBox `handle_peer_start_req`): answer with L1StartRsp, reset seq, treat the old session as lost and authenticate again.
- Status: this reset method is NEWLY WRITTEN and has not been tried yet.
