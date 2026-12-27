#!/usr/bin/env python3
"""Fills a folder with made-up phone contents, for the self-test and the screenshots.

Usage: demo.py FOLDER      (needs pillow, numpy and piexif)
"""
import io
import math
import os
import random
import shutil
import sys
import time
from pathlib import Path

import numpy as np
import piexif
from PIL import Image, ImageDraw, ImageFilter

HERE = Path(__file__).parent


def blend(top, bottom, height, width):
    t = np.linspace(0, 1, height)[:, None, None]
    column = np.array(top) * (1 - t) + np.array(bottom) * t
    return np.repeat(column, width, axis=1)


def ridge(rng, width, base, height, rough):
    x = np.arange(width) / width
    line = np.zeros(width)
    for octave in range(1, 7):
        line += np.sin(x * math.pi * 2 * octave * rough + rng.random() * 7) / octave ** 1.25
    return base - (line - line.min()) / np.ptp(line) * height


def scene(seed, palette, width, height, sea=False):
    """Layered hills or a beach under a coloured sky, with a little film grain."""
    rng = random.Random(seed)
    sky_top, sky_low, sun, far, near = palette
    pixels = blend(sky_top, sky_low, height, width)
    image = Image.fromarray(pixels.astype("uint8"))
    glow = Image.new("RGB", (width, height))
    x, y, r = width * rng.uniform(0.25, 0.75), height * rng.uniform(0.28, 0.42), height * 0.055
    ImageDraw.Draw(glow).ellipse([x - r * 3, y - r * 3, x + r * 3, y + r * 3], fill=tuple(c // 3 for c in sun))
    small = glow.resize((width // 8, height // 8)).filter(ImageFilter.GaussianBlur(height / 90))
    light = np.asarray(small.resize((width, height)), dtype="int16")
    image = Image.fromarray(np.clip(np.asarray(image, dtype="int16") + light, 0, 255).astype("uint8"))
    draw = ImageDraw.Draw(image)
    draw.ellipse([x - r, y - r, x + r, y + r], fill=sun)
    layers = 2 if sea else 5
    for i in range(layers):
        t = i / max(1, layers - 1)
        color = tuple(int(a * (1 - t) + b * t) for a, b in zip(far, near))
        line = ridge(rng, width, height * (0.62 + 0.11 * i), height * (0.10 if sea else 0.17), 1 + i * 0.5)
        draw.polygon([(0, height), *enumerate(line.tolist()), (width, height)], fill=color)
    if sea:
        top = int(height * 0.6)
        water = blend(tuple(int(c * 0.75) for c in sky_low), sky_top, int(height * 0.24), width)
        image.paste(Image.fromarray(water.astype("uint8")), (0, top))
        for _ in range(90):
            wx, wy = rng.random() * width, top + rng.random() * height * 0.22
            draw.line([wx, wy, wx + width * rng.uniform(0.02, 0.09), wy], fill=(255, 255, 255), width=max(1, height // 700))
        shore = ridge(rng, width, height * 0.86, height * 0.04, 0.8)
        draw.polygon([(0, height), *enumerate(shore.tolist()), (width, height)], fill=(233, 206, 163))
    grain = np.random.default_rng(seed).integers(-5, 6, (height, width, 1), dtype="int16")
    return Image.fromarray(np.clip(np.asarray(image, dtype="int16") + grain, 0, 255).astype("uint8"))


def save(image, path, orientation=1):
    small = image.copy()
    small.thumbnail((512, 512))
    buffer = io.BytesIO()
    small.save(buffer, "JPEG", quality=80)
    exif = piexif.dump({
        "0th": {piexif.ImageIFD.Make: b"vivo", piexif.ImageIFD.Orientation: orientation},
        "1st": {piexif.ImageIFD.Compression: 6}, "thumbnail": buffer.getvalue(),
    })
    image.save(path, "JPEG", quality=88, exif=exif)


DUSK = ((44, 52, 110), (250, 160, 120), (255, 226, 170), (150, 96, 130), (38, 28, 60))
DAY = ((88, 160, 226), (206, 232, 246), (255, 250, 220), (124, 164, 176), (34, 84, 66))
DAWN = ((120, 150, 200), (252, 214, 190), (255, 244, 214), (170, 160, 186), (70, 84, 110))
FOREST = ((150, 190, 190), (230, 240, 220), (255, 255, 235), (120, 160, 130), (22, 60, 44))
NIGHT = ((14, 18, 46), (64, 70, 130), (240, 240, 250), (44, 50, 96), (10, 12, 30))
PHOTOS = [
    ("Beach evening.jpg", DUSK, True), ("Hill walk.jpg", DAY, False), ("Morning mist.jpg", DAWN, False),
    ("Forest ridge.jpg", FOREST, False), ("Beach day.jpg", DAY, True), ("Night sky.jpg", NIGHT, False),
    ("Western Ghats.jpg", FOREST, False), ("Sunset point.jpg", DUSK, False), ("Panambur beach.jpg", DAWN, True),
]


def main():
    root = Path(sys.argv[1])
    shutil.rmtree(root, ignore_errors=True)
    phone = root / "internal"
    for folder in ["DCIM/Camera", "Pictures/Screenshots", "Pictures/Edited", "Download", "Documents/College", "Movies",
                   "Music", "Recordings", "Alarms", "Ringtones", "Podcasts", "Android/data",
                   "Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Images"]:
        (phone / folder).mkdir(parents=True)
    (root / "sdcard/Backup").mkdir(parents=True)
    now = time.time()

    def stamp(path, days):
        when = now - days * 86400
        os.utime(path, (when, when))

    camera = phone / "DCIM/Camera"
    for index, (name, palette, sea) in enumerate(PHOTOS):
        save(scene(index + 3, palette, 1600, 1200, sea), camera / name)
        stamp(camera / name, index * 2.3 + 0.1)
    # Stored sideways, the way phones save a photo that was taken upright.
    upright = scene(40, DAWN, 1200, 1600)
    save(upright.rotate(90, expand=True), camera / "Valley portrait.jpg", orientation=6)
    stamp(camera / "Valley portrait.jpg", 3)
    shutil.copy(HERE / "clip.mp4", camera / "Waves.mp4")
    stamp(camera / "Waves.mp4", 1)
    image = phone / "Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Images/IMG-0001.jpg"
    save(scene(60, DAY, 800, 600), image)
    for n in range(3):
        shot = Image.new("RGB", (540, 1200), [(28, 30, 38), (245, 246, 250), (18, 60, 90)][n])
        pen = ImageDraw.Draw(shot)
        for row in range(9):
            pen.rounded_rectangle([30, 120 + row * 112, 510 - 40 * (row % 3), 200 + row * 112], 18,
                                  fill=[(58, 62, 78), (222, 226, 236), (36, 96, 136)][n])
        shot.save(phone / f"Pictures/Screenshots/Screenshot {n + 1}.png")
    texts = {
        "Download/Timetable.pdf": 184_000, "Download/Boarding pass.pdf": 92_000, "Download/Phonebook.vcf": 12_000,
        "Download/Game.apk": 2_400_000, "Documents/Project report.docx": 640_000, "Documents/Budget.xlsx": 48_000,
        "Documents/Notes.txt": 1_200, "Documents/College/Assignment 1.pdf": 230_000, "Music/Morning raga.mp3": 3_100_000,
        "Recordings/Lecture.m4a": 1_900_000,
    }
    for index, (name, size) in enumerate(texts.items()):
        (phone / name).write_bytes(bytes([32]) * size)
        stamp(phone / name, index * 1.7 + 0.4)
    # Real ones, so that their pages can be drawn. "Assignment 1.pdf" stays damaged on purpose.
    page = Image.new("RGB", (1240, 1754), "white")
    pen = ImageDraw.Draw(page)
    pen.rectangle([110, 120, 1130, 230], fill=(36, 96, 160))
    for row in range(9):
        for column in range(5):
            box = [110 + column * 204, 290 + row * 150, 300 + column * 204, 420 + row * 150]
            pen.rectangle(box, fill=[(226, 236, 248), (250, 236, 214), (224, 242, 228)][(row * 2 + column) % 3])
    page.save(phone / "Download/Timetable.pdf", resolution=150)
    ticket = Image.new("RGB", (1240, 560), (250, 250, 252))
    pen = ImageDraw.Draw(ticket)
    pen.rectangle([0, 0, 1240, 130], fill=(190, 40, 60))
    for bar in range(60):
        pen.rectangle([800 + bar * 6, 220, 800 + bar * 6 + 1 + bar * 7 % 4, 460], fill="black")
    # Stored upright with a note to turn it, as scanners do.
    ticket.rotate(90, expand=True).save(phone / "Download/Boarding pass.pdf", resolution=150)
    scan = (phone / "Download/Boarding pass.pdf").read_bytes()
    plain = b"/Resources <<\n/ProcSet [ /PDF /ImageC ]\n"
    turned = b"/Rotate 90\n/Resources <<".ljust(len(plain) - 1) + b"\n"  # the same length keeps the file's index right
    assert plain in scan
    (phone / "Download/Boarding pass.pdf").write_bytes(scan.replace(plain, turned, 1))
    (phone / "Documents/Notes.txt").write_text("Field trip\n\n" + "Bring water, sunscreen and the camera.\n" * 20)
    shutil.copy(HERE / "song.mp3", phone / "Music/Morning raga.mp3")
    for name in ["Download/Timetable.pdf", "Download/Boarding pass.pdf", "Documents/Notes.txt", "Music/Morning raga.mp3"]:
        stamp(phone / name, 2)
    (root / "sdcard/Backup/contacts.vcf").write_text("BEGIN:VCARD\nEND:VCARD\n")


main()
