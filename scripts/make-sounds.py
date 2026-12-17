#!/usr/bin/env python3
"""Writes the chat's two short sounds into Sources/CherryFlow/Resources/Sounds/.

The tones are synthesized here from sine waves, so they are this repo's own work, released under CC0
(see Sources/CherryFlow/Resources/Sounds/LICENSE.md). Standard library only; the output is deterministic.
"""
import math
import os
import struct
import wave

RATE = 44100
OUT = os.path.join(os.path.dirname(__file__), "..", "Sources", "CherryFlow", "Resources", "Sounds")


def tone(notes, volume):
    """notes: (start s, frequency Hz, length s). Each note is a soft bell: quick attack, exponential decay."""
    end = max(s + l for s, _, l in notes)
    frames = [0.0] * int(RATE * (end + 0.02))
    for start, freq, length in notes:
        first = int(RATE * start)
        for i in range(int(RATE * length)):
            t = i / RATE
            attack = min(1.0, t / 0.006)
            decay = math.exp(-t * 7.0 / length)
            sample = math.sin(2 * math.pi * freq * t) + 0.25 * math.sin(4 * math.pi * freq * t)
            frames[first + i] += sample * attack * decay
    peak = max(abs(x) for x in frames) or 1.0
    return [x / peak * volume for x in frames]


def write(name, samples):
    path = os.path.join(OUT, name)
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(b"".join(struct.pack("<h", int(s * 32767)) for s in samples))
    print(path)


os.makedirs(OUT, exist_ok=True)
# Send: a quick rising pair, the message leaving.
write("chat-send.wav", tone([(0.0, 880.0, 0.09), (0.05, 1318.5, 0.12)], 0.35))
# Receive: a softer falling pair, the answer landing.
write("chat-receive.wav", tone([(0.0, 1046.5, 0.14), (0.08, 784.0, 0.2)], 0.32))
