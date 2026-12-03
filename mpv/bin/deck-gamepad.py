#!/usr/bin/env python3
"""Deck Player: мост геймпада.

mpv из Flathub собран без SDL, поэтому кнопки геймпада он не видит.
Этот скрипт читает геймпад напрямую из /dev/input (evdev) и отправляет
нажатия в mpv через IPC-сокет командами keydown/keyup с именами GAMEPAD_*.
Только стандартная библиотека Python.

Запуск: deck-gamepad.py <ipc-socket> [--device /dev/input/eventN]
"""
import fcntl
import glob
import json
import os
import re
import select
import socket
import struct
import sys
import time

EV_KEY, EV_ABS = 1, 3
EVENT = struct.Struct("llHHi")

BUTTONS = {
    304: "GAMEPAD_ACTION_DOWN",     # A
    305: "GAMEPAD_ACTION_RIGHT",    # B
    307: "GAMEPAD_ACTION_LEFT",     # X
    308: "GAMEPAD_ACTION_UP",       # Y
    310: "GAMEPAD_LEFT_SHOULDER",   # LB
    311: "GAMEPAD_RIGHT_SHOULDER",  # RB
    312: "GAMEPAD_LEFT_TRIGGER",    # LT (цифровой)
    313: "GAMEPAD_RIGHT_TRIGGER",   # RT (цифровой)
    314: "GAMEPAD_BACK",            # View
    315: "GAMEPAD_START",           # Menu
    317: "GAMEPAD_LEFT_STICK",      # L3
    318: "GAMEPAD_RIGHT_STICK",     # R3
    544: "GAMEPAD_DPAD_UP",
    545: "GAMEPAD_DPAD_DOWN",
    546: "GAMEPAD_DPAD_LEFT",
    547: "GAMEPAD_DPAD_RIGHT",
}

ABS_X, ABS_Y, ABS_Z, ABS_RX, ABS_RY, ABS_RZ, ABS_HAT0X, ABS_HAT0Y = 0, 1, 2, 3, 4, 5, 16, 17
# ось -> (клавиша для отрицательного, клавиша для положительного)
STICKS = {
    ABS_X: ("GAMEPAD_LEFT_STICK_LEFT", "GAMEPAD_LEFT_STICK_RIGHT"),
    ABS_Y: ("GAMEPAD_LEFT_STICK_UP", "GAMEPAD_LEFT_STICK_DOWN"),
    ABS_RX: ("GAMEPAD_RIGHT_STICK_LEFT", "GAMEPAD_RIGHT_STICK_RIGHT"),
    ABS_RY: ("GAMEPAD_RIGHT_STICK_UP", "GAMEPAD_RIGHT_STICK_DOWN"),
    ABS_HAT0X: ("GAMEPAD_DPAD_LEFT", "GAMEPAD_DPAD_RIGHT"),
    ABS_HAT0Y: ("GAMEPAD_DPAD_UP", "GAMEPAD_DPAD_DOWN"),
}
TRIGGERS = {ABS_Z: "GAMEPAD_LEFT_TRIGGER", ABS_RZ: "GAMEPAD_RIGHT_TRIGGER"}

# Виртуальный геймпад Steam Input — предпочтительный источник
PREFERRED = re.compile(r"x-?box|virtual|steam input", re.I)
EXCLUDE = re.compile(r"keyboard|mouse|touch|motion|sensor|accel|gyro", re.I)


def log(*args):
    print("[deck-gamepad]", *args, file=sys.stderr, flush=True)


def eviocgabs(axis):
    # _IOR('E', 0x40 + axis, struct input_absinfo) — 6 x int32
    return (2 << 30) | (24 << 16) | (ord("E") << 8) | (0x40 + axis)


def read_text(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return ""


def has_key_bit(caps, bit):
    words = caps.split()
    if not words:
        return False
    value = 0
    for w in words:
        value = (value << 64) | int(w, 16)
    return (value >> bit) & 1 == 1


def find_devices():
    found = []
    for sys_path in sorted(glob.glob("/sys/class/input/event*")):
        name = read_text(sys_path + "/device/name")
        caps = read_text(sys_path + "/device/capabilities/key")
        if not name or EXCLUDE.search(name):
            continue
        if not (has_key_bit(caps, 304) or has_key_bit(caps, 305)):
            continue
        found.append(("/dev/input/" + os.path.basename(sys_path), name))
    preferred = [d for d in found if PREFERRED.search(d[1])]
    return preferred or found


class Device:
    def __init__(self, path, name):
        self.path, self.name = path, name
        self.fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        self.ranges = {}
        for axis in list(STICKS) + list(TRIGGERS):
            try:
                buf = fcntl.ioctl(self.fd, eviocgabs(axis), bytes(24))
                _, lo, hi, _, _, _ = struct.unpack("6i", buf)
                if hi > lo:
                    self.ranges[axis] = (lo, hi)
            except OSError:
                pass

    def norm(self, axis, value):
        lo, hi = self.ranges.get(axis, (-32768, 32767) if axis in STICKS else (0, 255))
        if axis in (ABS_HAT0X, ABS_HAT0Y):
            return max(-1, min(1, value))
        if axis in TRIGGERS:
            return (value - lo) / float(hi - lo)
        mid = (lo + hi) / 2.0
        return (value - mid) / ((hi - lo) / 2.0)

    def close(self):
        try:
            os.close(self.fd)
        except OSError:
            pass


class Bridge:
    def __init__(self, sock_path, forced_device=None):
        self.sock_path = sock_path
        self.forced = forced_device
        self.sock = None
        self.devices = []
        self.down = {}  # клавиша -> счётчик источников
        self.axis_state = {}  # (fd, axis) -> клавиша, которая сейчас зажата
        self.last_scan = 0
        self.status = None

    # --- IPC ---
    def connect(self, timeout=30):
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.connect(self.sock_path)
                s.setblocking(False)
                self.sock = s
                return True
            except OSError:
                time.sleep(0.3)
        return False

    def send(self, *cmd):
        data = (json.dumps({"command": list(cmd)}) + "\n").encode()
        try:
            self.sock.sendall(data)
        except BlockingIOError:
            time.sleep(0.01)
            self.sock.sendall(data)

    def report(self, text):
        if text != self.status:
            self.status = text
            log(text)
            self.send("script-message", "deck-gamepad", text)

    # --- клавиши ---
    def press(self, key):
        n = self.down.get(key, 0)
        self.down[key] = n + 1
        if n == 0:
            self.send("keydown", key)

    def release(self, key):
        n = self.down.get(key, 0)
        if n <= 1:
            self.down.pop(key, None)
            if n == 1:
                self.send("keyup", key)
        else:
            self.down[key] = n - 1

    def release_all(self):
        for key in list(self.down):
            self.send("keyup", key)
        self.down.clear()
        self.axis_state.clear()

    # --- устройства ---
    def scan(self):
        self.last_scan = time.time()
        if self.devices:
            return
        candidates = [(self.forced, self.forced)] if self.forced else find_devices()
        denied = False
        for path, name in candidates:
            try:
                self.devices.append(Device(path, name))
            except PermissionError:
                denied = True
            except OSError:
                pass
        if self.devices:
            self.report("Геймпад: " + ", ".join(d.name for d in self.devices))
        elif denied:
            self.report("Геймпад: нет доступа к /dev/input")
        else:
            self.report("Геймпад не найден")

    def drop(self, dev):
        dev.close()
        self.devices.remove(dev)
        self.release_all()

    def handle_axis(self, dev, axis, value):
        v = dev.norm(axis, value)
        key_state = (dev.fd, axis)
        current = self.axis_state.get(key_state)
        if axis in TRIGGERS:
            target = TRIGGERS[axis] if v > (0.3 if current else 0.6) else None
        else:
            neg, pos = STICKS[axis]
            on, off = (0.5, 0.35) if axis not in (ABS_HAT0X, ABS_HAT0Y) else (0.5, 0.5)
            if current == neg and v < -off or current is None and v < -on:
                target = neg
            elif current == pos and v > off or current is None and v > on:
                target = pos
            else:
                target = None
        if target != current:
            if current:
                self.release(current)
            if target:
                self.press(target)
            if target:
                self.axis_state[key_state] = target
            else:
                self.axis_state.pop(key_state, None)

    def read_device(self, dev):
        try:
            data = os.read(dev.fd, EVENT.size * 64)
        except BlockingIOError:
            return
        except OSError:
            self.drop(dev)
            return
        if not data:
            self.drop(dev)
            return
        for off in range(0, len(data) - EVENT.size + 1, EVENT.size):
            _, _, etype, code, value = EVENT.unpack_from(data, off)
            if etype == EV_KEY and code in BUTTONS:
                if value == 1:
                    self.press(BUTTONS[code])
                elif value == 0:
                    self.release(BUTTONS[code])
            elif etype == EV_ABS and (code in STICKS or code in TRIGGERS):
                self.handle_axis(dev, code, value)

    def run(self):
        if not self.connect():
            log("нет соединения с mpv:", self.sock_path)
            return 1
        self.scan()
        while True:
            if not self.devices and time.time() - self.last_scan > 2:
                self.scan()
            fds = [d.fd for d in self.devices] + [self.sock.fileno()]
            ready, _, _ = select.select(fds, [], [], 1.0)
            if self.sock.fileno() in ready:
                try:
                    if not self.sock.recv(65536):
                        return 0  # mpv закрылся
                except BlockingIOError:
                    pass
                except OSError:
                    return 0
            for dev in list(self.devices):
                if dev.fd in ready:
                    self.read_device(dev)


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 2
    forced = None
    if "--device" in args:
        i = args.index("--device")
        forced = args[i + 1]
        del args[i:i + 2]
    try:
        return Bridge(args[0], forced).run()
    except (BrokenPipeError, ConnectionResetError):
        return 0
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    sys.exit(main())
