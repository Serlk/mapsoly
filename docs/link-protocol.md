# Mapsoly Link v1: one protocol for every accessory

Mapsoly talks to devices around it — the Mini display, the vehicle Bridge,
anything later — in one line protocol, whatever carries it: Bluetooth LE, USB
serial, a Unix socket on the Linux phone, TCP. The idea is the system GNSS
service's (`nmea.sock`): small text lines anyone can read, write, record and
replay. Status: the Mini v0.3 implements its side (2026-12-09); the Bridge,
Mapsoly and the Linux service do not yet (section 6).

## 1. Lines

```
$MLxxx,field,field,...*hh\r\n
```

- `$ML` and three capital letters name the message; then fields separated by
  commas; `*hh` is the XOR of the bytes between `$` and `*`, as in NMEA.
- A line without `*hh` is accepted (typed on a terminal); one with a wrong
  checksum is dropped.
- At most 255 bytes including the line end. UTF-8.
- Fields are read by position. A receiver ignores fields after the ones it
  knows and messages it does not know; an empty field means "unknown".
- Text fields never contain `,`, `*`, `$` or line ends: the sender replaces
  `,` with `;` and the others with a space.
- Numbers: `.` as the decimal point, SI units unless the field says
  otherwise (speed in km/h as on the road; times in ms of the sender's own
  clock, or ISO 8601 local time).

## 2. Transports

| Transport | Where | Carried how |
|---|---|---|
| BLE GATT | Mini, Bridge, phones | service `7c710000-31b7-4a2d-98c1-5a6f6c790001`; TX `7c710001-…` (notify + read: device to app), RX `7c710002-…` (write / write without response: app to device). A line may span several writes or notifications: the receiver reassembles up to `\n`. MTU 247 asked for. |
| USB serial (CDC) | Mini, Bridge | 115200 baud nominal; the same lines both ways. |
| Unix stream socket | Linux phone | `/run/mapsoly-link/link.sock` (section 5). Every client gets every device line; a line a client writes goes to the device it names. |
| TCP | anything with Wi-Fi | port 7470, same as the socket. |

**Security.** BLE needs an encrypted, authenticated link: LE Secure
Connections with numeric comparison (both screens show six digits; the
device's button says yes), bonded, so reconnecting is silent. The TX and RX
characteristics refuse an unencrypted peer. The Unix socket is mode 0660,
group `mapsoly`. Nothing here is ever routed off the device it runs on.

## 3. Messages

Device to app:

| Message | Fields | When |
|---|---|---|
| `MLHEL` | protocol version (1), kind (`mini`, `bridge`), name, firmware version, what it has (`imu+bat+rtc+disp+bzz+veh`, `can+obd`) | on connect, on request, every 30 s |
| `MLBAT` | mV, % (0-100), `dis` / `chg` | every 10 s |
| `MLSTL` | 1 lying still, 0 not | on change |
| `MLIMU` | ms, ax, ay, az (g), gx, gy, gz (°/s, rest bias removed) | at the rate asked by `MLSUB` (default: off) |
| `MLVEH` | ms, speed (km/h), RPM, coolant (°C), ECU voltage (V), load (%) | 2 Hz while fresh |
| `MLCAN` | ms, id (hex), flags (bit 0 extended, 1 RTR), data (hex) | raw frame samples, Bridge only |
| `MLTIM` | ISO local time of the device's clock | every 60 s when set |
| `MLSYS` | `sleep` / `awake` | before and after it sleeps |
| `MLPNG` | — | answer to `MLPNG` |

App to device:

| Message | Fields | Effect |
|---|---|---|
| `MLHEL` | as above | the device answers with its own |
| `MLNAV` | maneuver, distance to it (m), street, time left (s), way left (m); empty: no route | navigator page |
| `MLSPD` | speed (km/h), limit (km/h, empty if unknown), `ok` / `over` / `far` | speed and limit sign; red when over |
| `MLGPS` | `ok` / `suspect` / `nofix` | "GPS spoofed" warning |
| `MLTIM` | ISO local time | sets the device's clock |
| `MLBZZ` | ms (20-600) | one beep |
| `MLSUB` | stream (`IMU`), rate (Hz, 0-50) | starts or stops a stream |
| `MLPNG` | — | keep-alive |

Maneuvers: `straight`, `left`, `right`, `slight_left`, `slight_right`,
`sharp_left`, `sharp_right`, `keep_left`, `keep_right`, `exit_left`,
`exit_right`, `uturn`, `round`, `merge`, `depart`, `arrive`.

USB only, for development: `MLDBG` (state), `MLSCR` (the screen as raw
RGB565 after a `$MLSCR,w,h,bytes` line), `MLPAG` (next page), `MLCFG,key,value`
(`sleep`, `demo`, `ru`, `radio`), `MLBEN` (drawing benchmark).

Example, Mapsoly guiding to the Mini:
```
$MLNAV,right,350,Невский проспект,720,4200*hh
$MLSPD,63,60,over*hh
$MLGPS,ok*hh
```

## 4. What the accessories give Mapsoly

- **Speed from the car** (`MLVEH`, Bridge): the same input as OBD speed today
  (`addSpeedSample`): positioning between fixes and the spoofing check's
  "the car's own speed" (`noteSpeed`).
- **A motion sensor fixed to the car** (`MLIMU`, Mini): yaw rate from a gyro
  that does not move with the phone in a hand or a pocket. With the car's
  speed it carries the position through a spoofed or lost GNSS (dead
  reckoning: `addVelocitySample` with the integrated heading).
- **Stillness** (`MLSTL`): a device that lies still in a parked car.
- **A display** for the turn, the speed against the limit and the GPS state,
  where the phone is out of sight.

## 5. The Linux phone: a link service

On the Titan 2 a system service owns the radio links, as `t2-gnssd` owns the
receiver, and apps read a socket:

- `t2-linkd` (a name for the system's maintainers to choose): keeps bonded
  BLE links to the devices listed in `/etc/mapsoly-link/devices` (address,
  kind), reconnects, reassembles lines.
- `/run/mapsoly-link/link.sock`: every device line goes to every client,
  prefixed by nothing — the device is in `MLHEL`; a client that writes
  `@<address> <line>` sends it to that device, a plain line goes to all.
- Only while a client is connected are the links kept up (the radio costs
  battery), as with the GNSS sockets.
- Pairing (numeric comparison) through the desktop's Bluetooth agent.

Until then Mapsoly can talk BLE itself through BlueZ (D-Bus), as on Android.

## 6. What is still to be done

| Part | Work |
|---|---|
| Mini | done in v0.3 (BLE server, USB serial, the messages above, pairing on screen) |
| Bridge | the Link service next to its own (`MLHEL`, `MLVEH`, `MLCAN` from the CAN metrics), more than one client at a time (Mini and phone together), bonding |
| Mapsoly, Dart | `lib/link/`: line parser and writer (as `proto.h`), device registry, transports: BLE on Android (Kotlin bridge) and Linux (BlueZ D-Bus), the socket on Linux when it exists. Feed `MLVEH` speed and `MLIMU` yaw into positioning; send `MLNAV`, `MLSPD`, `MLGPS`, `MLTIM` while guiding; a settings page listing devices |
| Linux system | the link service and socket of section 5 |
