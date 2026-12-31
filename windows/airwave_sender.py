#!/usr/bin/env python3
"""
AirWave Windows PC Sender (Python quick-run edition)
Captures Windows system audio via WASAPI Loopback and streams ultra-low-latency
stereo PCM over LAN UDP to AirWave on macOS.

Install once on Windows:
    pip install pyaudiowpatch

Run:
    python airwave_sender.py
    python airwave_sender.py --host 192.168.1.42   # optional manual Mac IP
"""

import argparse
import json
import socket
import struct
import sys
import time

try:
    import pyaudiowpatch as pyaudio
except ImportError:
    print("Missing dependency: run `pip install pyaudiowpatch` on Windows.")
    sys.exit(1)

DISCOVERY_PORT = 59101
DEFAULT_AUDIO_PORT = 59100
FRAMES_PER_PACKET = 240  # ~5 ms @ 48 kHz (MTU-safe)


def discover_mac(timeout: float = 2.0):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.settimeout(timeout)
    try:
        sock.sendto(b"AIRWAVE_DISCOVER", ("255.255.255.255", DISCOVERY_PORT))
        data, addr = sock.recvfrom(1024)
        info = json.loads(data.decode("utf-8", errors="ignore"))
        return addr[0], int(info.get("port", DEFAULT_AUDIO_PORT)), info.get("name", "AirWave Mac")
    except Exception:
        return None
    finally:
        sock.close()


def main():
    parser = argparse.ArgumentParser(description="Stream Windows WASAPI Loopback audio to AirWave on macOS")
    parser.add_argument("--host", help="Optional Mac IP address (auto-discovers if omitted)")
    parser.add_argument("--port", type=int, default=DEFAULT_AUDIO_PORT)
    args = parser.parse_args()

    target_ip = args.host
    target_port = args.port
    target_name = target_ip or ""

    while not target_ip:
        print("Searching for AirWave on your Mac…")
        found = discover_mac()
        if found:
            target_ip, target_port, target_name = found
            print(f"Found {target_name} at {target_ip}:{target_port}")
        else:
            time.sleep(1.5)

    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    seq = 0

    with pyaudio.PyAudio() as p:
        wasapi_info = p.get_host_api_info_by_type(pyaudio.paWASAPI)
        default_speakers = p.get_device_info_by_index(wasapi_info["defaultOutputDevice"])
        if not default_speakers.get("isLoopbackDevice"):
            for loopback in p.get_loopback_device_info_generator():
                if default_speakers["name"] in loopback["name"]:
                    default_speakers = loopback
                    break

        sample_rate = int(default_speakers["defaultSampleRate"])
        channels = int(default_speakers["maxInputChannels"])
        print(f"Capturing WASAPI Loopback: {default_speakers['name']} ({sample_rate} Hz, {channels} ch)")
        print(f"Streaming to {target_name} ({target_ip}:{target_port}) — press Ctrl+C to stop.")

        def callback(in_data, frame_count, time_info, status):
            nonlocal seq
            if channels == 2:
                pcm = in_data
            else:
                # Duplicate mono to stereo
                samples = struct.unpack(f"<{frame_count}h", in_data)
                stereo = []
                for s in samples:
                    stereo.append(s)
                    stereo.append(s)
                pcm = struct.pack(f"<{frame_count * 2}h", *stereo)

            header = struct.pack("<4sBBBBII", b"AWAV", 1, 1, 2, 0, sample_rate, seq)
            seq = (seq + 1) & 0xFFFFFFFF
            try:
                udp.sendto(header + pcm, (target_ip, target_port))
            except OSError:
                pass
            return (None, pyaudio.paContinue)

        stream = p.open(
            format=pyaudio.paInt16,
            channels=channels,
            rate=sample_rate,
            frames_per_buffer=FRAMES_PER_PACKET,
            input=True,
            input_device_index=default_speakers["index"],
            stream_callback=callback,
        )
        stream.start_stream()
        try:
            while stream.is_active():
                time.sleep(0.5)
        except KeyboardInterrupt:
            print("\nStopped.")
        finally:
            stream.stop_stream()
            stream.close()


if __name__ == "__main__":
    main()
