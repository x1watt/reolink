# Reolink Video Doorbell WiFi (D340W)

The front-door camera this project targets. Everything here is either read
directly from the device over the LAN or extracted from its stock firmware
(`firmware/`), except a few clearly-marked published specifications.

## Identity (from `api.cgi GetDevInfo`, 192.168.178.142)

| Field | Value |
|-------|-------|
| Model name | Reolink Video Doorbell WiFi |
| Item number | D340W |
| Hardware version | DB_566128M5MP_W |
| Firmware version | v3.0.0.4662_2508071282 (build 2025-08-07) |
| Detail code | S36E1W7T4C0E010A |
| Device type | BELL (doorbell) |
| MAC | 94:b3:f7:6c:d9:c9 |
| Channels | 1 |

## Hardware

Derived from the firmware `.pak` (strings, filename) and the live API.

| Component | Value | Evidence |
|-----------|-------|----------|
| SoC | **Novatek NT98566** (internal NA51055) | kernel drivers `spi-na51055.ko`, `mmc_na51055`; init prefixed `Nvt`; board `DB_566128M5MP_W` (566=NT98566) |
| CPU | ARM Cortex-A9, ARMv7 EABI5 hard-float | busybox ELF `Version5 EABI, hard-float`, interp `ld-linux-armhf.so.3`; kernel Linux 4.19.91 |
| NPU | On-chip CNN accelerator (drives person/vehicle/animal AI) | pak strings `[ai][kdrv][cnn]`, `arm_ai_snap`, `ai_alarm_human` |
| Kernel | Linux 4.19.91 (preempt) | pak strings |
| Bootloader | U-Boot | pak strings `UBOOT_SDRAM_BASE`, `u-boot` |
| Image sensor | OmniVision **OS05A10**, 5 MP | init `nvt_sen_os05a10`; firmware filename says `OV05A10` |
| Wi-Fi | Realtek **RTL8812CU / RTL88x2CU** (dual-band 2.4/5 GHz USB) | pak driver `rtl88x2CU_WiFi_linux_v5.12.1 ...`, filename `WIFI8812` |
| Storage | 1× microSD slot (`diskNum: 1`) | `GetDevInfo` |
| Audio | 1 mic + 1 speaker, two-way | `GetEnc audio:1`, RTSP backchannel |
| Power | Wired (existing doorbell wiring / 12 V), permanently on | user setup |

## Video / audio (from `GetEnc`, RTSP SDP)

| Stream | Resolution | Codec | Frame rate | Bitrate | GOP |
|--------|-----------|-------|-----------|---------|-----|
| Main (`Preview_01_main`) | 2560×1920 (5 MP, 4:3) | H.264 High | 20 fps | 4096 kbps | 2 |
| Sub (`Preview_01_sub`) | 640×480 | H.264 High | 10 fps | 256 kbps | 4 |

- **Audio in**: AAC-LC, 16 kHz, mono (`MPEG4-GENERIC/16000`, config 1408).
- **Audio out (talk)**: G.711 µ-law, 8 kHz, mono over the ONVIF RTSP
  backchannel (`a=rtpmap:0 PCMU/8000`, `Require: www.onvif.org/ver20/backchannel`).

## Detection (from `GetEvents`, `GetAiState`, `GetAbility`)

- Button press → `visitor.alarm_state`.
- Motion → `md.alarm_state`, with an 80×60 zone grid (`GetMdAlarm`).
- AI, on-device NPU: **people**, **vehicle**, **dog_cat** supported;
  **face**, **package** present but unsupported on this unit.
- AI zone is a separate 80×60 grid (`GetAiAlarm`) with a `stay_time` dwell
  filter (currently 5 s) and sensitivity 60.

## LAN services / ports

| Port | Service |
|------|---------|
| 80 | HTTP — Reolink `api.cgi` JSON API |
| 554 | RTSP (video + AAC audio + µ-law backchannel) |
| 1935 | RTMP |
| 8000 | ONVIF (gSOAP) — motion event topic only, no visitor topic |
| 9000 | Baichuan (Reolink proprietary), also the "media port" |

HTTPS is available but disabled. Session-capped: a handful of concurrent
logins, then `max session` (-6/-5). See `../../doc/device-capabilities.md` for
the full protocol notes.

## Published specification (Reolink, for reference — not measured here)

- Field of view: ~135° horizontal (wide fisheye, matching the observed frame).
- Wi-Fi: dual-band 2.4/5 GHz (RTL8812CU is dual-band capable).
- microSD up to 256 GB.
- Person/vehicle detection, two-way audio, night vision.

## Firmware

See `firmware/` — the exact stock `.pak` running on this unit, downloaded from
Reolink's CDN and SHA256-verified against the community archive. The camera
reports `CheckFirmware → newFirmware: 0`, i.e. this is the latest build for
`DB_566128M5MP_W`.
