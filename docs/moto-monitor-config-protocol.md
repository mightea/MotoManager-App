# moto-monitor: configuration service (protocol version 2)

Status: **implemented by the firmware since 2026-12-13** (`firmware/src/config.c` in the
moto-monitor repository; byte table also in its `firmware/README.md`, "Configuration over
Bluetooth"). Flashed on the DK, not yet exercised from a phone. The app implements exactly this
document (`MotoManager/BatteryMonitor/MonitorConfigProtocol.swift`) and tests it against a mock
device that behaves as described here (`MockMonitorTransport.swift`). Change this file, the app
and the firmware together.

**Protocol 2 replaces protocol 1** (the app's first proposal). The hardware dropped the chemistry
jumper JP1 and AGM was added:

- `chemistry` (settings offset 1) is the **battery type**: 1 = flooded lead-acid (default),
  2 = LiFePO4, 3 = AGM. 0 ("follow JP1") no longer exists and is rejected.
- A third profile for **AGM** at offset 32: the settings are **40 bytes** (settings version 2 at first, now 3).
- Device info: `protocol_version` 2, `settings_version` 3, `chemistry_active` 1/2/3, `flags`
  bit 0 (JP1) always 0.

**Settings version 3** (firmware 0.2.4 and later) keeps the layout of version 2, but
`ripple_threshold_mv` is an **RMS** value (default 25, range 5 – 500) instead of peak-to-peak. The
firmware converts stored version 2 settings at boot (threshold back to 25 mV, the rest kept) and
rejects version 2 writes. Since 0.2.1 `parked_adv_interval_s` is 2 – 10 s, because legacy
advertising allows at most 10.24 s. The app reads and writes version 3 only; for an older board it
asks for a firmware update.

No protocol 1 board was ever deployed, so the app does not read protocol 1: it reports the version
it found and asks for a firmware update.

It covers the settings listed in the moto-monitor `PLAN.md` §4 ("Configuration and diagnostics
over Bluetooth"): one custom GATT service with four characteristics. Diagnostics stay on the
Nordic UART Service text log for now and are not part of this document.

## Design

- **One packed struct per characteristic**, little-endian, fixed length. No TLV, no fragmentation
  layer, no request/response state machine.
- **Settings are read and written as a whole** (40 bytes). The firmware validates the complete
  struct and stores all of it or nothing, so there is never a half-applied configuration. It maps to
  one `settings_save_one()` of the same struct.
- **All three battery profiles are always present**, so switching the battery type never needs a
  second write and the values of the other types are not lost.
- Ranges are fixed per settings version and listed here. The app checks them before writing; the
  firmware checks them again and rejects the write (PLAN: "checks every value against a fixed range
  and rejects the rest").

## Service

| | UUID | Properties | Length |
|---|---|---|---|
| Configuration service | `56490001-50B3-4DA8-88E5-C850F346BCE1` | | |
| Device info | `56490002-50B3-4DA8-88E5-C850F346BCE1` | read | 20 |
| Settings | `56490003-50B3-4DA8-88E5-C850F346BCE1` | read, write (with response) | 40 |
| Command | `56490004-50B3-4DA8-88E5-C850F346BCE1` | write (with response) | 1 |
| Name | `56490005-50B3-4DA8-88E5-C850F346BCE1` | read, write (with response) | 0 – 20 |

The service UUID does not need to be advertised: the app finds the board by the marker in its
scan response (see "Name"), by a name starting with `moto-monitor`, or by its BTHome service data,
then connects and discovers the service.

All multi-byte values are little-endian. Voltages are in millivolts at the battery.

### Device info (read, 20 bytes)

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 1 | `protocol_version` | 2. Raised when this table or the command set changes incompatibly |
| 1 | 1 | `settings_version` | version of the settings struct the firmware uses (3) |
| 2 | 1 | `fw_major` | firmware version |
| 3 | 1 | `fw_minor` | |
| 4 | 1 | `fw_patch` | |
| 5 | 1 | `hw_revision` | 0 = DK with test board, 1 = rev A |
| 6 | 4 | `fw_build` | u32, first 4 bytes of the git commit hash (0 if unknown) |
| 10 | 4 | `reset_reason` | u32, the Zephyr `hwinfo_get_reset_cause()` bit mask of the last reset |
| 14 | 4 | `uptime_s` | u32, seconds since boot |
| 18 | 1 | `chemistry_active` | 1 = flooded lead-acid, 2 = LiFePO4, 3 = AGM: what the firmware uses now |
| 19 | 1 | `flags` | bit 0: always 0 (was the JP1 jumper in protocol 1). bit 1: stored settings were discarded at boot (version mismatch or failed validation) and defaults are active. Other bits 0 |

A reader must accept a longer value and ignore the extra bytes, so fields can be appended without
a new protocol version. The app shows `reset_reason` bits it knows (Zephyr `RESET_PIN` = bit 0,
`RESET_SOFTWARE` 1, `RESET_BROWNOUT` 2, `RESET_POR` 3, `RESET_WATCHDOG` 4, `RESET_DEBUG` 5) and the
raw value.

### Settings (read / write, 40 bytes)

| Offset | Size | Type | Field | Unit | Default | Range |
|---|---|---|---|---|---|---|
| 0 | 1 | u8 | `settings_version` | | 3 | must be 3 |
| 1 | 1 | u8 | `chemistry` (battery type) | | 1 | 1 = flooded lead-acid, 2 = LiFePO4, 3 = AGM (also pure-lead TPPL) |
| 2 | 2 | u16 | `ripple_threshold_mv` | mV RMS | 25 | 5 – 500 |
| 4 | 1 | u8 | `running_on_readings` | readings | 2 | 1 – 10 |
| 5 | 1 | u8 | `running_off_readings` | readings | 3 | 1 – 10 |
| 6 | 2 | u16 | `crank_trigger_drop_mv` | mV | 1000 | 300 – 3000 |
| 8 | 2 | u16 | `crank_min_duration_ms` | ms | 200 | 50 – 1000 |
| 10 | 2 | u16 | `parked_adv_interval_s` | s | 10 | 2 – 10 |
| 12 | 1 | i8 | `tx_power_dbm` | dBm | 0 | −20 – +8 |
| 13 | 1 | u8 | `reserved` | | 0 | must be 0 |
| 14 | 2 | u16 | `gain_correction` | × 0.0001 | 10000 (= 1.0000) | 9500 – 10500 |
| 16 | 8 | | flooded lead-acid profile | | | |
| 24 | 8 | | LiFePO4 profile | | | |
| 32 | 8 | | AGM profile | | | |

Profile (8 bytes), used while that battery type is selected:

| Offset | Size | Type | Field | Unit | Default lead-acid | Default LiFePO4 | Default AGM | Range |
|---|---|---|---|---|---|---|---|---|
| 0 | 2 | u16 | `charge_ok_mv` | mV | 13800 | 13800 | 14100 | 12500 – 14800 |
| 2 | 2 | u16 | `overvoltage_mv` | mV | 15000 | 14600 | 15000 | 14000 – 16000 |
| 4 | 2 | u16 | `crank_good_mv` | mV | 10000 | 10000 (placeholder) | 10000 | 6000 – 12500 |
| 6 | 2 | u16 | `crank_replace_mv` | mV | 9600 | 9600 (placeholder) | 9600 | 6000 – 12500 |

Cross-field rules, for each of the three profiles: `charge_ok_mv < overvoltage_mv` and
`crank_replace_mv <= crank_good_mv`.

Meaning:
- `ripple_threshold_mv`: RMS alternator ripple on VSENSE above which a reading counts as "engine
  running". `running_on_readings` consecutive readings above it switch Running on,
  `running_off_readings` consecutive readings below it switch it off.
- `crank_trigger_drop_mv`: drop below the last reading that starts a crank capture.
  `crank_min_duration_ms`: a capture only counts as a crank if the voltage stays down this long.
  Since firmware 0.2.11 it must also drop suddenly and by at least 1.5 V (fixed in the firmware, not
  a setting), so switching the ignition on is not a crank.
- Crank rating: minimum ≥ `crank_good_mv` good, below `crank_replace_mv` replace, between weak.
  Since 0.2.11 attempts within 60 s of each other are one series and the first one is rated.
- Charging: running and voltage ≥ `charge_ok_mv`. Above `overvoltage_mv`: safety flag.
- `tx_power_dbm`: the firmware uses the nearest power the radio supports that is not above the
  value.
- `gain_correction`: the battery voltage is multiplied by `gain_correction / 10000`.

**Read** returns the values in use (defaults if nothing is stored).

**Write** rules, checked in this order; on failure nothing changes:

| Check | ATT error |
|---|---|
| offset is 0 and length is exactly 40 | `0x0D` Invalid Attribute Value Length (`BT_ATT_ERR_INVALID_ATTRIBUTE_LEN`) |
| `settings_version` equals the firmware's | `0x80` |
| battery type is 1, 2 or 3, every field in range, `reserved` is 0, cross-field rules hold | `0x81` |
| stored to flash | `0x82` if `settings_save_one()` fails |

On success the values apply from the next measurement on (advertising interval and TX power at
once) and survive a reset. Writes are with response only, so the app
always learns the result.

40 bytes need an ATT MTU of at least 43. iOS and Android negotiate a larger MTU right after
connecting (the test firmware already sets `CONFIG_BT_L2CAP_TX_MTU=247`), so prepared (long)
writes are not needed and may be left unsupported.

**Settings version.** The firmware stores the struct together with its version. At boot, a stored
struct with another version, another length or a value out of range is discarded: defaults apply
and bit 1 of the device info `flags` is set until the next successful write or reset command.
When the layout changes, the version is raised; the app refuses to edit a version it does not know
and says so.

### Command (write, 1 byte)

| Value | Command | Effect |
|---|---|---|
| `0x01` | reset to defaults | deletes the stored settings; defaults are active at once. The app reads Settings again afterwards |

Unknown values are rejected with ATT error `0x83`, a wrong length with `0x0D`.
`0x02`–`0x0F` are reserved (candidates: delete bonds, reboot into the boot window).

### Name (read / write, 0 – 20 bytes)

Added 2026-12-13 so that several boards in range can be told apart before they are linked to a
bike ("which of these is the BMW?"). It is its own characteristic and not part of the settings
struct: a name is identity, not tuning, so the settings version and "reset to defaults" leave it
alone.

- **Value:** the name as UTF-8, no terminating NUL, at most 20 bytes (not characters: "ä" is 2).
- **Default:** `moto-monitor XXXX`, where `XXXX` is the last two bytes of the board's Bluetooth
  identity address as four upper-case hex digits (`EEFF` for `AA:BB:CC:DD:EE:FF`). Two
  factory-fresh boards are therefore already distinguishable. 17 bytes. The app cannot compute
  this itself (iOS does not show the address); it only reads the name.
- **Read** returns the name in use (the default if none is stored).
- **Write** rules, checked in this order; on failure nothing changes:

| Check | ATT error |
|---|---|
| offset is 0 and length is at most 20 | `0x0D` |
| valid UTF-8, no byte below `0x20`, no `0x7F` | `0x81` |
| stored to flash | `0x82` |

- **A write of length 0** deletes the stored name; the default is in use again.
- The app trims leading and trailing spaces and never sends a name that is only spaces. The
  firmware does not have to check this.
- On success the board uses the name **at once** as GAP Device Name (0x2A00) and in the scan
  response (`bt_set_name()` and `bt_le_adv_update_data()`), and it survives a reset. The app does
  not wait for that: it stores the new name with the link itself.
- "Reset to defaults" (command `0x01`) does **not** change the name.
- Same security as the other characteristics (encrypted link on rev A).
- A firmware without this characteristic is fine: the app then hides the name field.

**Recognising a renamed board.** Today the app recognises a board by its name starting with
`moto-monitor`. A renamed board ("BMW R 100") no longer does. So the scan response also carries a
fixed marker that does not change:

| AD type | Bytes | Meaning |
|---|---|---|
| `0xFF` Manufacturer Specific Data | `FF FF 4D 4D` | company id `0xFFFF` (reserved for tests), then ASCII "MM" |

Scan response budget (31 bytes): name 2 + 20, marker 2 + 4 = 28. The advertisement itself (flags
and BTHome service data) is unchanged. The app treats a device as a moto-monitor if the marker is
present **or** the name starts with `moto-monitor`. Nothing else is listed: other BTHome sensors in range are left out.

### Application error codes

| Code | Meaning |
|---|---|
| `0x80` | settings version not supported |
| `0x81` | value out of range |
| `0x82` | could not store |
| `0x83` | unknown command |

## Security (rev A)

**The DK test firmware uses no encryption and no pairing:** anyone in range can change the
settings while the board is connectable. It is connectable only for 60 s after power-up and while
the engine runs; parked, it advertises every 10 s (default) and cannot be connected to. What follows is the
plan for rev A.

- All four characteristics need an encrypted link: `BT_GATT_PERM_READ_ENCRYPT` /
  `BT_GATT_PERM_WRITE_ENCRYPT`. The same for the diagnostics characteristics (the NUS TX CCC).
- Pairing: LE Secure Connections, "Just Works" (the board has no display or keys), with bonding,
  accepted only in the 60 s boot window.
- iOS has no API to start pairing. It pairs when the first protected read, write or subscription
  is answered with `0x0F` Insufficient Encryption or `0x05` Insufficient Authentication, and then
  repeats the request by itself. So the firmware only has to set the permissions; the app reads
  Device info right after connecting to trigger it.
- Outside the boot window an unbonded phone gets that error and no pairing. The app then tells the
  user to pull the fuse and connect within 60 s.
- If the board has deleted the bond but the phone still has it, iOS reports "peer removed pairing
  information"; the user must remove the device in the iOS Bluetooth settings and pair again. The
  app explains this.
- The DK test firmware may expose the service without encryption; the app works either way.

## Zephyr notes

```c
struct mm_profile {
	uint16_t charge_ok_mv;
	uint16_t overvoltage_mv;
	uint16_t crank_good_mv;
	uint16_t crank_replace_mv;
} __packed;

struct mm_settings {
	uint8_t  version;              /* MM_SETTINGS_VERSION = 3 */
	uint8_t  battery;              /* 1 lead-acid, 2 LiFePO4, 3 AGM */
	uint16_t ripple_threshold_mv;
	uint8_t  running_on_readings;
	uint8_t  running_off_readings;
	uint16_t crank_trigger_drop_mv;
	uint16_t crank_min_duration_ms;
	uint16_t parked_adv_interval_s;
	int8_t   tx_power_dbm;
	uint8_t  reserved;
	uint16_t gain_correction;
	struct mm_profile lead_acid;
	struct mm_profile lifepo4;
	struct mm_profile agm;
} __packed;
BUILD_ASSERT(sizeof(struct mm_settings) == 40);
```

The nRF54L15 is little-endian, so the struct is the wire format: the write callback copies the
buffer into a temporary struct, runs one `mm_settings_valid()` over a table of
`{offset, size, min, max}`, then assigns it and calls `settings_save_one("mm/cfg", ...)`. The
read callback is `bt_gatt_attr_read()` on the live struct.

## Open questions for the firmware side

1. **Running detection.** The test firmware uses voltage levels (`run_on` / `run_off` per
   chemistry); the plan is alternator ripple. *Decided 2026-12-14: RMS, see settings version 3.* This proposal only carries the ripple threshold. Is
   peak-to-peak in mV the right quantity (or RMS), and what is a sensible default and range once
   ripple has been measured on a bike? Should the voltage levels stay configurable as a fallback?
2. **Crank rating.** Should "skip the first ~50 ms" (inrush) and the ~4 V "lost connection" floor
   be settings too? Are the LiFePO4 crank thresholds wanted at all (no rating yet)?
3. **Parked advertising interval.** *Decided: 2 – 10 s, default 10 s.* Default 30 s or 60 s (PLAN §7)? Is 10 – 600 s the right range?
4. **TX power.** Which steps does the firmware accept on the nRF54L15, and is rounding down
   acceptable, or should unsupported values be rejected?
5. **Charging.** PLAN names "< 13.3 V not charging" and "13.8 – 14.6 V OK"; the test firmware has
   one `charge_ok` level. One threshold (as here) or two?
6. **Bonds.** How many bonds, and is a "delete bonds" command wanted (reserved `0x02`)?
7. **Device info.** Is the custom struct fine, or should firmware/hardware revision go into the
   standard Device Information Service (0x180A) instead?
8. **Name.** Decided with the firmware side on 2026-12-13, no open point: the marker
   `FF FF 4D 4D` is accepted; the default suffix is the last two bytes of the identity address;
   the scan response is updated at once, also while a phone is connected; GAP Device Name
   (0x2A00) stays read-only; 20 bytes is the limit and nothing else goes into the scan response.
9. **Diagnostics.** When the binary diagnostics format replaces the text log, it can become
   further characteristics of this service (live values, crank trace transfer, stored history).
