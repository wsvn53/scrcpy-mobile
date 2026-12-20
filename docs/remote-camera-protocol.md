# Remote Camera Streaming Protocol (`SCAM` v1)

## 1. Overview

`SCAM` v1 is a lightweight binary framing protocol over TCP used by **Scrcpy Remote (iOS)** to stream live camera frames from an iPhone/iPad directly to a companion **Android LSPosed virtual camera receiver** while an ADB/Scrcpy session is active.

Because camera capture and Scrcpy remote control run inside the same foreground iOS application, iOS does not suspend camera access while the user interacts with the Android device.

## 2. Transport & Connection Model

- **Protocol**: TCP (`IPv4` / `IPv6`, `TCP_NODELAY = true` to disable Nagle buffering).
- **Roles**:
  - **Android receiver**: TCP Server listening on port **`19527`** (default, configurable).
  - **iOS sender (`Scrcpy Remote`)**: TCP Client connecting to `<android_ip>:<port>` (defaults to the active Scrcpy session host and port `19527`, editable in the PiP overlay).
- **Byte Order**: Network byte order (**Big-Endian**) for all multi-byte integer fields.
- **Session Lifecycle**:
  - Opening a TCP connection and sending frames activates the virtual camera feed on Android.
  - Closing the TCP connection immediately signals the Android receiver to tear down the virtual stream and restore the device's physical camera.

## 3. Packet Format

Every packet consists of a **fixed 20-byte Big-Endian header** immediately followed by `payload_len` bytes of payload data:

```
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                    Magic ("SCAM" = 0x5343414D)                |  Bytes 0..3
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|    version    |     codec     |     flags     | rot_quarters  |  Bytes 4..7
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|             width             |            height             |  Bytes 8..11
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                            pts_ms                             |  Bytes 12..15
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                          payload_len                          |  Bytes 16..19
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                        payload bytes ...                      |  Bytes 20..(20+payload_len-1)
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

### Field Reference

| Offset | Size | Type | Name | Description |
| --- | --- | --- | --- | --- |
| `0..3` | 4 B | ASCII | `magic` | Fixed ASCII signature `"SCAM"` (`0x53, 0x43, 0x41, 0x4D`). |
| `4` | 1 B | `uint8` | `version` | Protocol version. Must be `0x01`. |
| `5` | 1 B | `uint8` | `codec` | Payload codec / packet type (see table below). |
| `6` | 1 B | `uint8` | `flags` | Bitmask of frame attributes (see table below). |
| `7` | 1 B | `uint8` | `rotation_quarters` | Clockwise rotation in 90° steps: `0`=0°, `1`=90°, `2`=180°, `3`=270°. |
| `8..9` | 2 B | `uint16` BE | `width` | Frame width in pixels (`0` for heartbeat packets). |
| `10..11` | 2 B | `uint16` BE | `height` | Frame height in pixels (`0` for heartbeat packets). |
| `12..15` | 4 B | `uint32` BE | `pts_ms` | Monotonic presentation timestamp in milliseconds (wraps modulo 2³²). |
| `16..19` | 4 B | `uint32` BE | `payload_len` | Payload length in bytes. Valid range: `0 .. 8_388_608` (8 MiB max). |
| `20..` | `payload_len` B | bytes | `payload` | Codec-specific payload bytes (omitted when `payload_len == 0`). |

### Codec Values (`byte 5`)

| Value | Name | Description |
| --- | --- | --- |
| `0x01` | H.264 Annex-B | Raw H.264 NAL units delimited by 4-byte start codes (`00 00 00 01`). |
| `0x02` | JPEG | Complete single-frame JPEG image (`FF D8 ... FF D9`). |
| `0x03` | RAW NV12 | Tightly-packed uncompressed NV12 (`W * H * 3 / 2` bytes, zero stride padding). |
| `0x04` | H.265 / HEVC Annex-B | Raw HEVC NAL units delimited by `00 00 00 01`, with `VPS/SPS/PPS` prepended before each keyframe (All-Intra, no B-frames). |
| `0x7F` | Heartbeat | Keep-alive packet. `payload_len` MUST be `0`. |

### Flags Bitmask (`byte 6`)

| Bit | Mask | Name | Description |
| --- | --- | --- | --- |
| 0 | `0x01` | `is_keyframe` | Frame is an IDR keyframe (H.264) or independent keyframe (JPEG). |
| 1 | `0x02` | `is_config` | Payload contains decoder configuration only (e.g., H.264 SPS/PPS). |
| 2 | `0x04` | `mirror_horizontal` | Receiver should mirror the image horizontally (e.g., front camera preview). |
| 3..7 | `0xF8` | Reserved | Must be `0` in v1; receivers should ignore unknown bits. |

## 4. Codec Payload Requirements

### 4.1 H.264 Annex-B (`0x01`)

- Framing: Every NAL unit MUST be prefixed with the 4-byte Annex-B start code `0x00 0x00 0x00 0x01`.
- Mid-stream join / recovery: **SPS (NAL type 7) and PPS (NAL type 8) MUST immediately precede every IDR keyframe (NAL type 5)** inside the same packet payload, and `flags` bit 0 (`is_keyframe`) MUST be set.
- Recommended iOS encoder settings (`VideoToolbox`):
  - Capture preset: `1280x720` (`hd1280x720`), `NV12` (`kCVPixelFormatType_420YpCbCr8BiPlanarFullRange`).
  - `RealTime = true`, `AllowFrameReordering = false` (no B-frames for minimum latency).
  - Baseline/Main profile, ~2 Mbps target bitrate, keyframe interval every 30 frames (~1 s).
  - Force an immediate keyframe on initial connection and after every TCP reconnect.

### 4.2 JPEG (`0x02`)

- Payload is a self-contained JPEG frame (typically ~15 fps at quality ~0.78).
- `flags` bit 0 (`is_keyframe`) SHOULD be set on every JPEG packet because each frame is independently decodable.
- Designed as a fast, ultra-compatible fallback for Android QR code scanners and camera pipelines sensitive to H.264 hardware decoder initialization latency.

### 4.3 Heartbeat (`0x7F`)

- Sent every **1000 ms** if no video frame has been transmitted during the preceding interval.
- `width = 0`, `height = 0`, `flags = 0`, `rotation_quarters = 0`, `payload_len = 0`.
- Allows the Android receiver to distinguish an idle connection from a dead peer.

## 5. Backpressure & Reconnection Guidelines

- **Drop-oldest backpressure**: Senders MUST NOT buffer unbounded frame queues when TCP transmission slows down. Keep at most one pending frame slot and drop stale unsent frames (preferring to retain pending keyframes over non-keyframes) to keep end-to-end latency minimal.
- **Reconnect**: On transient socket errors, senders reconnect with bounded exponential backoff (e.g., 0.5 s -> 1 s -> 2 s -> 4 s -> 5 s max).
- **Clean disconnect**: Stopping streaming or ending the Scrcpy session MUST immediately close the TCP socket, release the encoder, and stop camera capture.

## 6. Validation Rules

Receivers and parsers MUST reject packets where:
- Available header bytes < 20
- `magic != "SCAM"`
- `version != 0x01`
- `codec` is not one of `0x01`, `0x02`, `0x03`, `0x04`, `0x7F`
- `rotation_quarters > 3`
- `payload_len > 16_777_216`
- `codec == 0x7F` and `payload_len != 0`

## 7. Bidirectional Control Protocol (`SCMC` v1, Port 19527 Multiplexed)

Control connections share TCP port `19527` with `SCAM` video streams and are distinguished by the 4-byte ASCII magic `"SCMC"` (`0x53 0x43 0x4D 0x43`). All multi-byte integers are **Big-Endian**.

### Common 8-Byte Header
- `[0..3]`: `"SCMC"` (`0x53 0x43 0x4D 0x43`)
- `[4]`: `version = 0x01`
- `[5]`: `type` (`0x01 = CMD_SUBSCRIBE`, `0x02 = CMD_PING`, `0x03 = CMD_PONG`, `0x10 = EVT_CAMERA_STATE`)
- `[6..7]`: `payload_len` (`uint16` BE)

### `EVT_CAMERA_STATE` (20 bytes total: 8-byte header + 12-byte payload)
- `[8]`: `state` (`uint8`): `0 = IDLE`, `1 = BACK_ACTIVE`, `2 = FRONT_ACTIVE`
- `[9]`: `flags` (`uint8`): bit 0 (`0x01`) = `filtered_applied`
- `[10..11]`: `target_width` (`uint16` BE)
- `[12..13]`: `target_height` (`uint16` BE)
- `[14..15]`: `active_streams` (`uint16` BE)
- `[16..19]`: `seq` (`uint32` BE, monotonic sequence number)
