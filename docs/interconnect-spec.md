# Direct BLE communication spec for the quick app (`@system.interconnect`)

> This document specifies how messages are sent and received directly over BLE (`FE95`, `vela-v5`) between the iOS app (`ios-app/`) and the Xiaomi Vela quick app (`watch-app/band-nav`, API `@system.interconnect`) **without going through Mi Fitness**, serving step 4 in [docs/dev-notes.md](dev-notes.md#L24-L26) for the **Xiaomi Smart Band 10** (`miwear.watch.o66gl`).

---

## 1. Reference sources cross-checked

| Source | Scope / Version | What it contributes to this spec |
|---|---|---|
| **Gadgetbridge Issue #7218** | `Gadgetbridge/issue_7218.json` & `Gadgetbridge/issue_7218_comments.json` | Real captures on a Band 9 (`20/6`, `20/9`), the behaviour of `getApkStatus()`, confirmation of the 20-byte SHA-1 and the role of `20/7` |
| **Gadgetbridge PR #7204** | Commit `b45ce6d` (`Gadgetbridge/pr_7204.diff`, `Gadgetbridge/XiaomiRpkService.java`, `Gadgetbridge/wear_thirdparty_app.proto`) | Real captures on the **Xiaomi Smart Band 10** (`20/4`, `20/6`, `20/7`, `20/8`), the `launch → launched → message` flow |
| **AstroBox-NG-Module-Pb** | Commit `03a9201` ([wear.proto](https://github.com/AstralSightStudios/AstroBox-NG-Module-Pb/blob/03a9201/protos/xiaomi/wear.proto), [wear_thirdparty_app.proto](https://github.com/AstralSightStudios/AstroBox-NG-Module-Pb/blob/03a9201/protos/xiaomi/wear_thirdparty_app.proto), [wear_common.proto](https://github.com/AstralSightStudios/AstroBox-NG-Module-Pb/blob/03a9201/protos/xiaomi/wear_common.proto)) | The complete Protobuf definitions of `WearPacket` (`type=20`) and `ThirdpartyApp` (`subtype 0..20`) |
| **AstroBox-NG-Module-Core & PluginSystem** | `Core` (`AstroBox-NG-Module-Core`) & `PluginSystem` (`AstroBox-NG-Module-PluginSystem`) | Packaging, AES-128-CTR encryption, the L1 SAR window over BLE, automatically pushing `20/7 (CONNECTED)`, getting the fingerprint from `20/0` |
| **AstroBox-NG-Plugin-MiWear-InterconnectFetch** | Commit `0a7833e` ([PROTOCOL.md](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/PROTOCOL.md), [fetch.rs](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/src/fetch.rs), [handshake.rs](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/src/handshake.rs), [transfer.rs](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/src/transfer.rs)) | The size limit of a single `interconnect` frame (16 KiB), the deadlock trap when sending in a burst without ACK, the fragmentation and sliding-window protocol |
| **OpenVela `frameworks_runtimes_feature`** | Commit `e20440f` (`OpenVela/interconnect.jidl`, `OpenVela/interconnect_impl.cpp`) | Runtime behaviour of `@system.interconnect` on the band (`onRequired`, `instance()`, `send()`, `onmessage`, `onopen`, `onclose`, `onerror`) |
| **Project internal docs** | [docs/ble-auth-spec.md](ble-auth-spec.md), [docs/findings.md](findings.md) | The BLE `FE95` basics (`5e`/`5f`), the `A5 A5` framing, the `vela-v5` session and the Band 10 navigation requirements |

The Gadgetbridge and OpenVela files written as text are local downloads of the PR/issue (they are not included in this repository).

---

## 2. Transport layer, AES-128-CTR encryption and acknowledgements (`Ack`)

Every `interconnect` message (`Command type=20`, including `20/0`, `20/4`, `20/6`, `20/7`, `20/8`, `20/9`) runs on the **same Protobuf command channel** that was set up after `vela-v5` authentication completed in [docs/ble-auth-spec.md](ble-auth-spec.md#L264-L273):

1. **Channel & L1/L2 frames**:
   - `A5 A5` framing (`PacketType.data = 3`), sent through characteristic `005E` (Phone → Band) and received as notifications on `005F` (Band → Phone).
   - `channel = 1` (`L2Channel.Pb`), `opcode = 2` (`L2OpCode.WriteEnc` / `OpCode.encrypted`).
   - References: [layer2.rs#L10-L51,L147-L157](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/packet/v2/layer2.rs#L10-L51), [thirdparty_app.rs#L63-L65](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/components/thirdparty_app.rs#L63-L65), [shared.rs#L114-L125](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/components/shared.rs#L114-L125).

2. **Encryption with AES-128-CTR is mandatory, like every other `Pb` command**:
   - **Phone → Band (`20/0`, `20/4`, `20/7`, `20/8`, ...)**: the Protobuf payload of the `WearPacket` is encrypted with **`AES-128-CTR(key = encKey, iv = encKey)`** (the IV is reset for every packet).
   - **Band → Phone (`20/0` response, `20/6`, `20/9`, ...)**: the received payload is decrypted with **`AES-128-CTR(key = decKey, iv = decKey)`**.
   - References: [cipher.rs#L89-L113,L178-L194](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/packet/cipher.rs#L89-L113), [docs/ble-auth-spec.md#L267-L271](ble-auth-spec.md#L267-L271).

3. **Two-layer `Ack` mechanism (L1 has an Ack, the application has no Ack of its own)**:
   - **`A5 A5` frame layer (L1)**: because it goes over `L2Channel.Pb`, every `Data` frame received **must be answered immediately with an L1 `Ack` frame** (`type=1`, same `seq`, no cumulative delay; AstroBox-NG also enables immediate `Ack` for `L2Channel::Pb`). Reference: [sar/mod.rs#L792-L798](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/sar/mod.rs#L792-L798).
   - **Application layer (`20/8`, `20/9`)**: there is no dedicated Protobuf response packet for each message sent (fire-and-forget / UDP-like at the `20` command layer; on the quick app side, calling `send()` gets a success callback from the internal pipe `uv_miwear_send` on the watch). If you need confirmation that it reached the app logic, design your own `ack` / `id` field inside the application JSON. References: [thirdparty_app.rs#L33-L45](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/components/thirdparty_app.rs#L33-L45), `Gadgetbridge/issue_7218.json`, `OpenVela/interconnect_impl.cpp#L446-L503`.

---

## 3. Protobuf structure of `Command type = 20` (`THIRDPARTY_APP`)

### 3.1. The `WearPacket` / `Command` envelope

According to [wear.proto#L28-L82](https://github.com/AstralSightStudios/AstroBox-NG-Module-Pb/blob/03a9201/protos/xiaomi/wear.proto#L28-L82) (cross-checked against `MiWearCommand` in [docs/ble-auth-spec.md](ble-auth-spec.md#L121-L126)):

| Field # | Field name | Wire Type | Protobuf type | Value / Meaning |
|---|---|---|---|---|
| `1` | `type` | `0` (varint) | `WearPacket.Type` | `20` (`THIRDPARTY_APP`) |
| `2` | `id` (i.e. `subtype`) | `0` (varint) | `uint32` | Sub-command code `ThirdpartyAppID` (`0..20`) |
| `22` | `thirdparty_app` | `2` (length-delimited) | `ThirdpartyApp` | The sub-command content (may be omitted for commands that only have `type`+`id`, like the `20/0` request) |
| `100` | `error_code` | `0` (varint) | `ErrorCode` | The common error code if any (`0=NO_ERROR`, `1=NOT_SUPPORT`, `4=PARAM_ERROR`, `255=UNKNOWN`) |

### 3.2. The `subtype` list (`ThirdpartyAppID`) of `type = 20`

Compiled from [wear_thirdparty_app.proto#L7-L55](https://github.com/AstralSightStudios/AstroBox-NG-Module-Pb/blob/03a9201/protos/xiaomi/wear_thirdparty_app.proto#L7-L55), `Gadgetbridge/XiaomiRpkService.java#L57-L65` and [thirdparty_app.rs#L67-L214](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/components/thirdparty_app.rs#L67-L214):

| `subtype` (`id`) | Enum name (`ThirdpartyAppID`) | Direction | Field in `ThirdpartyApp` (inside `Command.field22`) | Purpose |
|---|---|---|---|---|
| `0` | `GET_INSTALLED_LIST` | Phone ↔ Watch | Request: empty; Response: field `1` (`AppItem.List`) | Get the list of installed quick apps (with `package_name` + a 20B `fingerprint`) |
| `1` | `PREPARE_INSTALL_APP` | Phone ↔ Watch | Req: field `2` (`AppInstaller.Request`); Rsp: field `3` (`AppInstaller.Response`) | Ask permission to install an `.rpk` before pushing it over the `Mass` channel |
| `2` | `REPORT_INSTALL_RESULT` | Watch → Phone | field `4` (`AppInstaller.Result`) | Report the `.rpk` install result (`0=SUCCESS`, `1=FAILED`, `2=VERIFY_FAILED`) |
| `3` | `REMOVE_APP` | Phone → Watch | field `5` (`BasicInfo`) | Uninstall a quick app |
| `4` | `LAUNCH_APP` | Phone → Watch | field `6` (`LaunchInfo`) | Open a quick app on the band (to a specific `uri`/page or the default) |
| `5` | `SYNC_PERMISSION_INFO` | Phone → Watch | field `7` (`PermissionInfo.List`) | Sync the quick app's permissions |
| **`6`** | **`REQUEST_PHONE_APP_STATUS`** | **Watch → Phone** | **field `5` (`BasicInfo`)** | **The band asks for the phone app's status / reports that a quick app has just opened and initialised `interconnect`** |
| **`7`** | **`SYNC_PHONE_APP_STATUS`** | **Phone → Watch** | **field `8` (`PhoneAppStatus`)** | **The phone reports the connection status (`1=CONNECTED`, `2=DISCONNECTED`, `3=UNINSTALLED`)** |
| **`8`** | **`SEND_PHONE_MESSAGE`** | **Phone → Watch** | **field `9` (`MessageContent`)** | **Send a message from the phone to the quick app (`onmessage`)** |
| **`9`** | **`SEND_WEAR_MESSAGE`** | **Watch → Phone** | **field `9` (`MessageContent`)** | **Send a message from the quick app (`conn.send`) to the phone** |
| `10..20` | `REQUEST_WECHAT_LICENSE` … `SYNC_CURRENT_BLOOD_GLUCOSE` | Depends on the feature | fields `10, 12..20` *(note: the `proto` skips tag `11`)* | Specialised commands (WeChat, MiHome, timetable, blood glucose) |

### 3.3. Details of the sub-messages used by `interconnect` (`0`, `4`, `6`, `7`, `8`, `9`)

Reference: [wear_thirdparty_app.proto#L57-L144](https://github.com/AstralSightStudios/AstroBox-NG-Module-Pb/blob/03a9201/protos/xiaomi/wear_thirdparty_app.proto#L57-L144).

1. **`BasicInfo`** (used directly at field `5` for `subtype=6`, and nested at field `1` inside `LaunchInfo`, `PhoneAppStatus`, `MessageContent`):
   - Field `1` (`string`, wire `2`): `package_name`: the quick app's package id (for example `"com.tanduy.bandnav"`).
   - Field `2` (`bytes`, wire `2`): `fingerprint`: the **20-byte SHA-1** of the certificate that signed the `.rpk`.

2. **`AppItem.List` & `AppItem`** (in `subtype=0`, field `1` of `ThirdpartyApp`):
   - `AppItem.List`: field `1` (`repeated AppItem`, wire `2`).
   - `AppItem`:
     - Field `1` (`string`, wire `2`): `package_name`
     - Field `2` (`bytes`, wire `2`): `fingerprint` (20-byte SHA-1)
     - Field `3` (`uint32`, wire `0`): `version_code`
     - Field `4` (`bool`, wire `0`): `can_remove`
     - Field `5` (`string`, wire `2`): `app_name`

3. **`LaunchInfo`** (in `subtype=4`, field `6` of `ThirdpartyApp`):
   - Field `1` (`BasicInfo`, wire `2`): `basic_info` (`package_name` + 20B `fingerprint`)
   - Field `2` (`string`, wire `2`): `uri`: the page/URI to open on the band (for example `"hap://app/com.tanduy.bandnav/pages/index"` or the `package_name` itself; `Gadgetbridge/PR #7204` confirms that the Band 10 accepts both the `.rpk`'s `package_name` and the band's internal package).

4. **`subtype = 6` (`REQUEST_PHONE_APP_STATUS`) — Watch → Phone**:
   - Placed in `ThirdpartyApp` field `5` (`BasicInfo`).
   - The full example Protobuf bytes when the band sends it (from `Gadgetbridge/XiaomiRpkServiceTest.java#L798` on a **Mi Band 10**):
     - `08 14` (`type=20`), `10 06` (`subtype=6`), `b2 01 <len>` (field `22` `thirdparty_app`), `2a <len>` (field `5` `BasicInfo`), inside it `0a <len> <package_name>` + `12 14 <20-byte sha1>`.
   - **Why the two sources use different names**:
     - `AstroBox-NG` names it `REQUEST_PHONE_APP_STATUS` because when a quick app opens and initialises `@system.interconnect`, the band proactively sends `20/6` to ask for the status of the app on the phone.
     - `Gadgetbridge PR #7204` names it `CMD_RPK_LAUNCHED` (reusing `rpkDel` at field `5`) because when the phone sends `20/4` (`LAUNCH_APP`) to open the app on a Band 10, the Band 10 opens the app → the quick app runs `onRequired`/`instance()` → sends `20/6` back to the phone.
     - In terms of Protobuf wire structure, **the two descriptions are completely identical**.

5. **`subtype = 7` (`SYNC_PHONE_APP_STATUS`) — Phone → Watch**:
   - Placed in `ThirdpartyApp` field `8` (`PhoneAppStatus`, tag `0x42`).
   - `PhoneAppStatus`:
     - Field `1` (`BasicInfo`, wire `2`): `basic_info` (`package_name` + 20B `fingerprint`).
     - Field `2` (`enum Status`, wire `0` varint): `status`:
       - `1` = `CONNECTED` (the phone app is connected/ready)
       - `2` = `DISCONNECTED` (the phone app disconnected)
       - `3` = `UNINSTALLED` (the phone app is not installed / was removed)
   - *Cross-check note*: In `Gadgetbridge/pr_7204.diff#L13,L25` the PR author mistakenly named the `20/7` field `8` as `RpkSessionEnd` (`unknown2 = 1`), but the cross-checking comment on the Band 9 in `Gadgetbridge/pr_7204_comments.json` and [wear_thirdparty_app.proto#L129-L139](https://github.com/AstralSightStudios/AstroBox-NG-Module-Pb/blob/03a9201/protos/xiaomi/wear_thirdparty_app.proto#L129-L139) both confirm that it is `PhoneAppStatus` (`1/2/3`), which can be sent to answer `20/6` or pushed proactively at any time during a BLE session.

6. **`subtype = 8` (`SEND_PHONE_MESSAGE`, Phone → Watch) & `subtype = 9` (`SEND_WEAR_MESSAGE`, Watch → Phone)**:
   - Both are placed in `ThirdpartyApp` field `9` (`MessageContent`, tag `0x4A`).
   - `MessageContent`:
     - Field `1` (`BasicInfo`, wire `2`): `basic_info` (`package_name` + 20B `fingerprint`).
     - Field `2` (`bytes`, wire `2`): `content`: the message data as UTF-8 (usually a JSON string).
   - *Notes*:
     - Phone → Watch direction (`20/8`): in Issue #7218 the author observed that the band may accept any string in `content` and pass it into `onmessage({ data })`; but in the Watch → Phone direction (`20/9`), the runtime `interconnect_impl.cpp` requires the `data` parameter of the JS `conn.send({ data })` to be an `FT_TYPE_OBJECT` (i.e. a JS object, serialised to a JSON string by `ft_to_string`) and non-empty (`OpenVela/interconnect_impl.cpp#L607-L632`). To keep both directions consistent (as `InterconnectFetch` does), use JSON in both directions.
     - On the `Band 9` (Issue #7218), the `fingerprint` field in `BasicInfo` may be omitted in some cases when sending `20/8`, but on the **Band 10** (captured from Mi Fitness in `Gadgetbridge/XiaomiRpkServiceTest.java#L795-L799`) and in `AstroBox-NG` the full 20-byte `fingerprint` is always filled in. So `ios-app/` must always fill in both `package_name` + `fingerprint`.

---

## 4. Computing the `fingerprint` & extracting it from an `.rpk` or `certificate.pem`

### 4.1. Algorithm and standard format

- The `fingerprint` is the **SHA-1 (20 raw binary bytes)** hash of the **DER-encoded X.509** certificate (not SHA-256, not the bare public key, and when put into Protobuf `BasicInfo.fingerprint` it must be passed as 20 `bytes`, not as a 40-character hex string).
- Cross-check: the default debug certificate of `aiot-toolkit` (`CN=localhost`) gives `SHA-1(DER)` = `383e40c4a180876d76b830b9e358bda92322c487`, matching byte for byte the real capture in `Gadgetbridge Issue #7218`. <!-- test-vector: DEBUG_FP, public debug certificate of aiot-toolkit -->

### 4.2. Three ways to get the `fingerprint`

1. **Recommended at iOS app runtime — get it straight from the band through `20/0`**:
   - After BLE authentication, send `Command{ type=20, subtype=0 }` (`GET_INSTALLED_LIST`).
   - The band returns an `AppItem.List` in which the entry with `package_name == "com.tanduy.bandnav"` already carries the `fingerprint` (20 bytes) matching the `.rpk` currently installed on the band, even if the user re-signed it with another debug or release key.
   - Both `AstroBox-NG` ([thirdpartyapp.rs#L201-L236](https://github.com/AstralSightStudios/AstroBox-NG-Module-PluginSystem/blob/f1eebbd/src/api/host/thirdpartyapp.rs#L201-L236)) and `Gadgetbridge` (`Gadgetbridge/XiaomiRpkService.java#L127-L133,L258-L259`) use this approach.

2. **From the `certificate.pem` file**:
   - The `certificate.pem` file (at `sign/debug/certificate.pem` or `sign/release/certificate.pem` in the quick app project) holds the X.509 certificate in PEM form (`-----BEGIN CERTIFICATE----- ... -----END CERTIFICATE-----`).
   - Algorithm: take the Base64 between the `BEGIN/END CERTIFICATE` markers → decode the Base64 into a **DER** byte array → compute the **SHA-1** (20 bytes).
   - Check command on macOS/Linux:
     `openssl x509 -in certificate.pem -noout -fingerprint -sha1`
     (remove the `:` separators to get 40 hex characters / 20 binary bytes).

3. **Extract directly from the packaged `.rpk`**:
   - Verified on the packaging structure of `aiot-toolkit` (`com.tanduy.bandnav.debug.1.0.0.rpk`):
     1. Open the `.rpk` as a ZIP file and read the entry `META-INF/CERT`.
     2. `META-INF/CERT` **is itself a nested ZIP file** (containing `hash.json`), with an Android-v2-style signing block carrying the magic **`"RPK Sig Block 42"`** inserted right before the **Central Directory** (`cd_offset` is read at offset `+16`, `u32 LE`, in the End of Central Directory record `PK\x05\x06`).
     3. The structure of the `RPK Sig Block 42` block at the end of the part before the Central Directory:
        `[u64 LE block_size] [ID-Value pairs...] [u64 LE block_size] [16B "RPK Sig Block 42"]`
        (step back `16B magic + 8B block_size` from `cd_offset` to read `block_size`, which gives the start of the block).
     4. Among the ID-Value pairs (`[u64 LE pair_len] [u32 LE pair_id] [value]`), find the pair with `pair_id = 0x01000101` (the signature block).
     5. Read the start of `value` through the `u32 LE` length fields:
        `signers_len (4B)` → `signer_len (4B)` → `signed_data_len (4B)` → `digests_len (4B)`.
     6. Skip the next `digests_len` bytes to reach the certificate list: read `certs_len (4B u32 LE)`, then `cert0_len (4B u32 LE)`, then read the next **`cert0_len` bytes**: that is the X.509 certificate in **DER** form.
     7. Compute the **SHA-1** over those `cert0_len` DER bytes to get exactly the 20-byte `fingerprint`.

---

## 5. Connection lifecycle & how the band reports that an app is open / closed

### 5.1. Sequence diagram between the iPhone and the Quick App

```mermaid
sequenceDiagram
    participant Q as Quick App (@system.interconnect)
    participant FW as Band 10 firmware (miwear / FE95)
    participant P as iPhone App (BLE + AES-128-CTR)

    Note over P,FW: BLE GATT + vela-v5 authentication done
    P->>FW: [20/0] GET_INSTALLED_LIST (if the 20B fingerprint is not known yet)
    FW-->>P: [20/0] AppItem{package="com.tanduy.bandnav", fingerprint=20B}
    Note over P,FW: Proactively report that the iOS app is ready (the band does not remember the old state)
    P->>FW: [20/7] SYNC_PHONE_APP_STATUS (status=1 CONNECTED)

    alt Case A: the user opens the app on the band
        Q->>FW: require('@system.interconnect') / instance()
        FW-->>P: [20/6] REQUEST_PHONE_APP_STATUS (field 5 BasicInfo)
        Note over P: Confirms that the quick app has just opened & initialised interconnect!
        P->>FW: [20/7] SYNC_PHONE_APP_STATUS (status=1 CONNECTED)
        FW-->>Q: onopen({isReconnected}) + flush the send() queue
    else Case B: the phone opens the quick app on the band
        P->>FW: [20/4] LAUNCH_APP (BasicInfo, uri="com.tanduy.bandnav" or hap://...)
        FW->>Q: Launch the quick app
        Q->>FW: instance()
        FW-->>P: [20/6] REQUEST_PHONE_APP_STATUS (field 5 BasicInfo)
        P->>FW: [20/7] SYNC_PHONE_APP_STATUS (status=1 CONNECTED)
        FW-->>Q: onopen({isReconnected})
    end

    Note over Q,P: Two-way data exchange
    P->>FW: [20/8] SEND_PHONE_MESSAGE (BasicInfo, content=UTF-8 JSON)
    FW-->>Q: onmessage({ data })
    Q->>FW: conn.send({ data: {...} })
    FW-->>P: [20/9] SEND_WEAR_MESSAGE (BasicInfo, content=JSON)

    Note over Q,FW: When the app on the band is closed
    Q->>FW: onDestroy → uv_miwear_close() (closes the internal pipe)
    Note over FW,P: There is NO Command type=20 packet reporting "closed" to the phone
```

### 5.2. How the band reports that an app is open / closed — detailed analysis

1. **How the band reports that an app is open (`20/6`)**:
   - According to the OpenVela source (`OpenVela/interconnect_impl.cpp#L854-L914`), as soon as the quick app loads the `@system.interconnect` module (`onRequired`) or calls `interconnect.instance()`, the watch firmware automatically calls `uv_miwear_connect(...)` and sends **`Command{type=20, subtype=6}`** over BLE/SPP.
   - According to Issue #7218, the band sends `20/6` **every time the quick app is tapped open** or **when the band wakes its screen again while that quick app is on screen**.
   - If the phone does **not** answer with `20/7 (status=1)` in time, the band-side connection falls into a disconnected state (`DISCONNECTED` / `getApkStatus()` times out with `TIMEOUT`), the `conn.send()` calls queued on the band are cancelled by timeout, and `diagnosis()` returns an error (`kTimeout = 204` or `kDisconnect = 1006`).
   - So on `ios-app/`, **receiving `20/6` means two things**: (1) the quick app is **open** on the band, and (2) it must immediately send **`20/7 (status=1 CONNECTED)`** to unlock `onopen` + `onmessage` + `send()` for the quick app.

2. **Why push `20/7 (CONNECTED)` right after the BLE connection (without waiting for `20/6`)**:
   - As `AstroBox-NG` analyses in [interconnect_link.rs#L13-L15,L197-L245,L281-L309](https://github.com/AstralSightStudios/AstroBox-NG-Module-PluginSystem/blob/f1eebbd/src/interconnect_link.rs#L13-L15), every new BLE session is a clean session: **the band does not remember the `CONNECTED` state from the previous connection**.
   - If the quick app was already open on the band before the phone reconnected over BLE, proactively sending `20/7 (status=1)` right after `vela-v5` authentication succeeds makes the band switch `MIWEAR_STATUS_PHONE_CONNECTED` back on and triggers `onopen({ isReconnected: false/true })` in the quick app.

3. **The band does NOT send a Protobuf packet reporting "app closed"**:
   - In the whole `wear_thirdparty_app.proto` definition (`subtype 0..20`), `XiaomiRpkService.java`, `AstroBox-NG` and `interconnect_impl.cpp`: **there is no Watch → Phone `Command type=20` message that reports that a quick app has quit/closed**.
   - When the user quits the quick app on the band, `system_interconnect_onDestroy` only calls `uv_miwear_close(miwear_)` to close the local pipe inside the firmware (`OpenVela/interconnect_impl.cpp#L523-L530,L841-L849`).
   - **Consequences for `ios-app/`**:
     - The phone cannot rely on a system event to know for sure that the user has just swiped the quick app away or that the screen has turned off.
     - If it needs to know whether the quick app is still alive on the navigation screen, the practical solution is: (a) the quick app proactively sends a JSON status message in the lifecycle `onShow` / `onHide` / `onDestroy` (if the runtime manages to run `conn.send` before tearing down) or answers a periodic `ping` / `ack` packet from `ios-app/`, and (b) if `ios-app/` needs to bring the navigation screen back up, it can use `20/4` (`LAUNCH_APP`) and wait for `20/6` from the band.

4. **State mapping on the Quick App side (`@system.interconnect`)**:
   - `interconnect.instance()` (or `import interconnect from '@system.interconnect'`): initialises the connection singleton by the `package` of the `.rpk` itself (note: `interconnect_impl.cpp#L861,L896-L898` takes `FeatureGetPackageName`, or `info.package` if an `AppInfo` is passed, and triggers `connect()` as soon as it is `require`d).
   - `conn.onopen = (data) => {}`: runs on receiving `20/7` with `status=1`; `data.isReconnected` is `true` if it moved from the first connecting state, `false` if reconnecting afterwards (`OpenVela/interconnect_impl.cpp#L170-L174,L706-L723`).
   - `conn.onmessage = (msg) => {}`: receives the string from `20/8` at `msg.data` (`OpenVela/interconnect_impl.cpp#L205-L209,L751-L764`).
   - `conn.onclose = (info) => {}`: runs on receiving `20/7` with `status=2` (`DISCONNECTED`) or `status=3` (`UNINSTALLED`, `code=1001`) (`OpenVela/interconnect_impl.cpp#L177-L199,L729-L737`).
   - `conn.getReadyState()`: returns `{ status: 1 }` if `CONNECTED`, `{ status: 2 }` otherwise (`OpenVela/interconnect_impl.cpp#L932-L977`).

---

## 6. Message size limits & the fragmentation strategy for this project

### 6.1. Real limits at each layer

| Layer | Recorded limit | Reference source | Technical notes |
|---|---|---|---|
| **`A5 A5` frame (L1)** | Theoretical maximum `65535` B (16-bit `len`); `L1StartReq` declares `mps = 64512` B | [layer1.rs#L78](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/packet/v2/layer1.rs#L78), [sar/mod.rs#L410](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/sar/mod.rs#L410) | This is the protocol frame limit, **not** the real buffer size of the quick app or BLE |
| **BLE GATT write (`005E`)** | Real GATT write fragment `[20, 512]` B (`BandBox`); `AstroBox-NG` uses `chunk_size_ble = 244` B, `tx_win = 4..16` | [docs/ble-auth-spec.md#L48](ble-auth-spec.md#L48), [config.rs#L11](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/config.rs#L11), [sar/mod.rs#L74-L85](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/sar/mod.rs#L74-L85) | A message larger than the MTU is cut into several GATT packets; sending too fast easily clogs the BLE queue |
| **`interconnect` channel (single message)** | `AstroBox-NG-Plugin-MiWear-InterconnectFetch` blocks a single packet over **`16,384` characters** (`16 KiB`); `res_pack.rs` blocks at **`18,000` characters** | [fetch.rs#L30,L578-L592](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/src/fetch.rs#L30), [PROTOCOL.md#L171](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/PROTOCOL.md#L171), [res_pack.rs#L34](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/res_pack.rs#L34) | Going past this threshold in one `20/8` or `20/9` message easily clogs the BLE/QAIC send queue or hangs/drops the watch side |
| **Fragmentation over `interconnect` (several `20/8` messages)** | `FetchBridge` defaults to **`4,096` bytes/chunk** (limit `[256, 65536]`), a window of **`4` chunks** with an application `ACK`; `res_pack` BLE/legacy takes `maxTextChars <= 18000` | [handshake.rs#L32-L53](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/src/handshake.rs#L32-L53), [transfer.rs#L1-L26](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/src/transfer.rs#L1-L26), [res_pack.rs#L250-L253](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/res_pack.rs#L250-L253) | **The deadlock lesson from `FetchBridge v2 → v3`**: firing several `20/8` in a row without waiting for the quick app's `ACK` hard-blocks the BLE/QAIC queue |

### 6.2. Recommendations for `miband-research` (`band-nav`)

1. **Turn instruction & position packets (small JSON)**:
   - Usually `< 500` bytes, sent directly in **one `20/8` packet** (`BasicInfo` + a JSON string). Low latency, no need to chunk.
2. **jpg/png map image packets (`212 × 520` at most; do NOT use WebP because Vela's `<image>` only supports png and jpg)**:
   - Since `20/8` reaches the JS quick app through `interconnect` as a string (`msg.data`), a jpg/png image has to be `base64` encoded (about 33% larger) and **chunked at the application layer** (like the `frameId` / `chunkIndex` / `chunkCount` / `data` design in [docs/findings.md](findings.md)).
   - **Recommended safe threshold over BLE**: keep each `20/8` JSON chunk after Base64 encoding **≤ 2–4 KB** (about `1.5–3 KB` of raw image per chunk), combined with a **small window (`window = 2..4`) or an ACK per frame/group of chunks from the quick app (`20/9`)** before pushing the next batch, to avoid the buffer overflow / deadlock that `InterconnectFetch` and `BandBox` hit over BLE.

---

## 7. Points to verify experimentally on the Mi Band 10 (`miwear.watch.o66gl`)

1. **`20/4` (`LAUNCH_APP`) vs opening the app by hand**: PR #7204 confirmed that `20/4 → 20/6 → 20/8` works on the Band 10 over RFCOMM SPP; try it over BLE `FE95` to see whether the Band 10 (`o66gl`) accepts `20/4` over BLE and whether `uri` should be `"com.tanduy.bandnav"` or `"hap://app/com.tanduy.bandnav/pages/index"`.
2. **Proactive `20/7` vs only answering `20/6`**: Check on `o66gl` firmware whether `com.tanduy.bandnav` can open the channel as soon as it receives `20/7 (CONNECTED)` from the iPhone, even when the Band 10 has just turned BLE on and the app was already open before.
3. **The real size threshold of one `20/8` message on `o66gl`**: Measure how many KB (1 KB, 2 KB, 4 KB, 8 KB, 16 KB) of one `20/8` message the Band 10 accepts over BLE `FE95` without the quick app's `onmessage` dropping or truncating it.
4. **Coexistence with Mi Fitness on the iPhone**: Like the note at [docs/ble-auth-spec.md#L315](ble-auth-spec.md#L315), check how BLE link sharing behaves (`shared_link` in [sar/mod.rs#L428-L468](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/sar/mod.rs#L428-L468)) when Mi Fitness iOS also holds a background connection to the Band 10.
5. **Android emulation mode when using `interconnect`**: In [docs/ble-auth-spec.md#L314](ble-auth-spec.md#L314), reporting `deviceModel = "iPhone"` at `Auth Step 3` may cause the band to hide the Quick App entry or handle permissions differently; test whether, when reporting `"iPhone"`, `20/0`, `20/4`, `20/6`, `20/7`, `20/8`, `20/9` work normally on `o66gl` (or whether an Android model has to be emulated).

---

## 8. Reference file index

| Topic | File / line range |
|---|---|
| `WearPacket` (`type=20`, field `22`) | [wear.proto#L28-L82](https://github.com/AstralSightStudios/AstroBox-NG-Module-Pb/blob/03a9201/protos/xiaomi/wear.proto#L28-L82) |
| `ThirdpartyApp` schema (`subtype 0..20`) | [wear_thirdparty_app.proto#L7-L144](https://github.com/AstralSightStudios/AstroBox-NG-Module-Pb/blob/03a9201/protos/xiaomi/wear_thirdparty_app.proto#L7-L144) |
| `interconnect` messages (`0,4,6,7,8,9`) on the Rust host side | [thirdparty_app.rs#L10-L221](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/components/thirdparty_app.rs#L10-L221) |
| Getting the `fingerprint` from `20/0` (`GET_INSTALLED_LIST`) | [resource.rs#L71-L81,L141-L185,L214-L220](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/components/resource.rs#L71-L81), [thirdpartyapp.rs#L201-L236](https://github.com/AstralSightStudios/AstroBox-NG-Module-PluginSystem/blob/f1eebbd/src/api/host/thirdpartyapp.rs#L201-L236) |
| `Pb` packaging + AES-128-CTR encryption | [layer2.rs#L10-L51,L147-L157](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/packet/v2/layer2.rs#L10-L51), [cipher.rs#L89-L113,L178-L194](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/packet/cipher.rs#L89-L113) |
| BLE chunk/window parameters & `Ack` for `Pb` | [config.rs#L1-L14](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/config.rs#L1-L14), [sar/mod.rs#L64-L98,L428-L468,L792-L798](https://github.com/AstralSightStudios/AstroBox-NG-Module-Core/blob/a7cf2f5/src/device/xiaomi/sar/mod.rs#L64-L98) |
| Automatically pushing `20/7 (CONNECTED)` & the session keeping mechanism | [interconnect_link.rs#L1-L35,L161-L309](https://github.com/AstralSightStudios/AstroBox-NG-Module-PluginSystem/blob/f1eebbd/src/interconnect_link.rs#L1-L35) |
| Size limits & fragmentation with `ACK` on `interconnect` | [PROTOCOL.md#L28-L62,L152-L185](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/PROTOCOL.md#L28-L62), [fetch.rs#L30,L578-L592](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/src/fetch.rs#L30), [handshake.rs#L25-L53](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/src/handshake.rs#L25-L53), [transfer.rs#L1-L45](https://github.com/AstralSightStudios/AstroBox-NG-Plugin-MiWear-InterconnectFetch/blob/0a7833e/src/transfer.rs#L1-L45) |
| Real captures on Band 9 & Band 10 (Gadgetbridge) | `Gadgetbridge/issue_7218.json`, `Gadgetbridge/pr_7204_comments.json`, `Gadgetbridge/XiaomiRpkService.java#L55-L273`, `Gadgetbridge/pr_7204.diff#L788-L850` |
| `@system.interconnect` runtime on Xiaomi Vela | `OpenVela/interconnect.jidl#L17-L90`, `OpenVela/interconnect_impl.cpp#L82-L210,L604-L765,L831-L977,L1194-L1220` |
