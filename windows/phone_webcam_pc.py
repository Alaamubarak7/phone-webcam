"""Phone Webcam - Windows receiver.

Receives the video from the Phone Webcam Android app (Wi-Fi, hotspot or USB cable)
and exposes it as a virtual webcam ("OBS Virtual Camera").
"""
import base64
import json
import os
import socket
import subprocess
import sys
import threading
import time
import urllib.request

import cv2
import numpy as np

try:
    import pyvirtualcam
except Exception:  # lets the module import for testing
    pyvirtualcam = None

APP_PKG = "com.phonewebcam.phone_webcam"
HTTP_PORT = 8080
BEACON_PORT = 8081
CFG_PATH = os.path.join(os.path.expanduser("~"), ".phone_webcam.json")
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
ROTATIONS = {
    "0": None,
    "90": cv2.ROTATE_90_CLOCKWISE,
    "180": cv2.ROTATE_180,
    "270": cv2.ROTATE_90_COUNTERCLOCKWISE,
}


class VirtualCamError(Exception):
    pass


# ---------------------------------------------------------------- adb / USB
def adb_exe():
    base = getattr(sys, "_MEIPASS", os.path.dirname(os.path.abspath(__file__)))
    p = os.path.join(base, "platform-tools", "adb.exe")
    return p if os.path.exists(p) else "adb"


def adb(*args, timeout=20):
    return subprocess.run([adb_exe(), *args], capture_output=True, text=True,
                          timeout=timeout, creationflags=NO_WINDOW)


def usb_prepare(say):
    say("Checking USB connection...")
    try:
        adb("start-server")
        lines = adb("devices").stdout.splitlines()[1:]
    except FileNotFoundError:
        raise RuntimeError("adb tool not found.")
    devs = [l.split("\t") for l in lines if "\t" in l]
    if not devs:
        raise RuntimeError("No phone found. Plug in the USB cable and turn on "
                           "USB debugging in Developer options.")
    serial, state = devs[0][0], devs[0][1]
    if state == "unauthorized":
        raise RuntimeError("Look at the phone screen and tap 'Allow USB debugging'.")
    if state != "device":
        raise RuntimeError(f"Phone is not ready (state: {state}).")
    adb("-s", serial, "forward", f"tcp:{HTTP_PORT}", f"tcp:{HTTP_PORT}")
    adb("-s", serial, "shell", "monkey", "-p", APP_PKG,
        "-c", "android.intent.category.LAUNCHER", "1")
    say("USB connected. Starting the phone app...")
    return f"http://127.0.0.1:{HTTP_PORT}/video"


# ---------------------------------------------------------------- Wi-Fi discovery
class Discovery(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.found = {}
        self.lock = threading.Lock()

    def run(self):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("", BEACON_PORT))
        except OSError:
            return
        while True:
            try:
                data, addr = s.recvfrom(1024)
            except OSError:
                return
            parts = data.decode(errors="ignore").split("|")
            if len(parts) >= 3 and parts[0] == "PHONEWEBCAM":
                with self.lock:
                    self.found[addr[0]] = (parts[1], parts[2], time.time())

    def devices(self):
        now = time.time()
        with self.lock:
            return [f"{ip}:{port}" for ip, (_n, port, t) in self.found.items()
                    if now - t < 5]


# ---------------------------------------------------------------- video
def read_frames(resp, stop):
    """Yield decoded BGR frames from the phone's multipart MJPEG stream."""
    while not stop.is_set():
        line = resp.readline()
        if not line:
            return
        if line.lower().startswith(b"content-length:"):
            n = int(line.split(b":")[1])
            while True:
                l = resp.readline()
                if l in (b"\r\n", b"\n", b""):
                    break
            data = resp.read(n)
            if len(data) < n:
                return
            img = cv2.imdecode(np.frombuffer(data, np.uint8), cv2.IMREAD_COLOR)
            if img is not None:
                yield img


def transform(frame, cfg):
    rot = ROTATIONS.get(cfg.get("rot", "0"))
    if rot is not None:
        frame = cv2.rotate(frame, rot)
    if cfg.get("mirror"):
        frame = cv2.flip(frame, 1)
    if cfg.get("flip"):
        frame = cv2.flip(frame, 0)
    return frame


class Streamer(threading.Thread):
    def __init__(self, app):
        super().__init__(daemon=True)
        self.app = app
        self.stop = threading.Event()

    def say(self, text):
        if self.stop.is_set():
            return
        try:
            self.app.root.after(0, self.app.status.set, text)
        except Exception:
            pass

    def resolve_url(self):
        cfg = self.app.cfg
        if cfg["mode"] == "usb":
            return usb_prepare(self.say)
        addr = cfg["addr"].strip().replace("http://", "").split("/")[0]
        if not addr:
            self.say("Searching for your phone...\nOpen the phone app, or type its address above.")
            return None
        if ":" not in addr:
            addr += f":{HTTP_PORT}"
        return f"http://{addr}/video"

    def run(self):
        while not self.stop.is_set():
            try:
                url = self.resolve_url()
                if url is None:
                    self.stop.wait(1)
                    continue
                self.session(url)
                if not self.stop.is_set():
                    self.say("Connection lost. Reconnecting...")
                    self.stop.wait(1.5)
            except VirtualCamError as e:
                self.say(str(e))
                break
            except OSError:
                self.say("Cannot reach the phone. Is the phone app open and streaming?\nRetrying...")
                self.stop.wait(2.5)
            except Exception as e:
                self.say(f"{e}\nRetrying...")
                self.stop.wait(2.5)
        try:
            self.app.root.after(0, self.app.on_stopped, self)
        except Exception:
            pass

    def session(self, url):
        self.say("Connecting to the phone...")
        resp = urllib.request.urlopen(url, timeout=6)
        latest = {"f": None, "err": None, "n": 0}

        def reader():
            try:
                for img in read_frames(resp, self.stop):
                    latest["f"] = img
                    latest["n"] += 1
            except Exception as e:
                latest["err"] = str(e)
            latest["err"] = latest["err"] or "stream ended"

        threading.Thread(target=reader, daemon=True).start()
        try:
            t0 = time.time()
            while latest["f"] is None and not latest["err"] and not self.stop.is_set() \
                    and time.time() - t0 < 10:
                time.sleep(0.02)
            if latest["f"] is None:
                if self.stop.is_set():
                    return
                raise RuntimeError("No video received from the phone.")

            cfg = self.app.cfg
            first = transform(latest["f"], cfg)
            h, w = first.shape[:2]
            if pyvirtualcam is None:
                raise VirtualCamError("Virtual camera library missing.")
            try:
                cam = pyvirtualcam.Camera(width=w, height=h, fps=30,
                                          fmt=pyvirtualcam.PixelFormat.BGR)
            except Exception as e:
                raise VirtualCamError(
                    "Could not start the virtual camera.\nInstall OBS Studio, open it once, "
                    "close it, then press Start again.") from e
            with cam:
                count, t_fps = 0, time.time()
                n0 = latest["n"]
                while not self.stop.is_set() and not latest["err"]:
                    out = transform(latest["f"], self.app.cfg)
                    if out.shape[:2] != (h, w):
                        break  # rotation/resolution changed: restart session
                    cam.send(out)
                    count += 1
                    if self.app.cfg.get("preview") and count % 3 == 0:
                        self.push_preview(out)
                    if time.time() - t_fps >= 1:
                        got = latest["n"] - n0
                        n0 = latest["n"]
                        count, t_fps = 0, time.time()
                        self.say(f"LIVE  {w}x{h}\nReal frames from phone: {got} fps "
                                 "(the virtual camera repeats frames to stay at 30)\n"
                                 "In Zoom / Teams / Meet choose 'OBS Virtual Camera'.")
                    cam.sleep_until_next_frame()
        finally:
            try:
                resp.close()
            except Exception:
                pass

    def push_preview(self, frame):
        h, w = frame.shape[:2]
        small = cv2.resize(frame, (320, max(1, int(320 * h / w))))
        ok, png = cv2.imencode(".png", small)
        if ok:
            b64 = base64.b64encode(png.tobytes()).decode("ascii")
            try:
                self.app.root.after(0, self.app.show_preview, b64)
            except Exception:
                pass


# ---------------------------------------------------------------- GUI
class App:
    def __init__(self, root):
        import tkinter as tk
        from tkinter import ttk
        self.tk = tk
        self.root = root
        root.title("Phone Webcam")
        root.geometry("480x650")
        root.resizable(False, False)

        saved = {}
        try:
            with open(CFG_PATH) as f:
                saved = json.load(f)
        except Exception:
            pass

        self.mode = tk.StringVar(value=saved.get("mode", "wifi"))
        self.addr = tk.StringVar(value=saved.get("addr", ""))
        self.rot = tk.StringVar(value=saved.get("rot", "0"))
        self.mirror = tk.BooleanVar(value=saved.get("mirror", False))
        self.flip = tk.BooleanVar(value=saved.get("flip", False))
        self.preview = tk.BooleanVar(value=saved.get("preview", True))
        self.status = tk.StringVar(value="Choose how to connect, then press Start.")
        self.cfg = {}
        self.streamer = None
        self.auto = True

        pad = {"padx": 12, "pady": 4}
        f1 = ttk.LabelFrame(root, text="1. Connection")
        f1.pack(fill="x", **pad)
        ttk.Radiobutton(f1, text="Wi-Fi / Hotspot (auto-detect or type the address)",
                        variable=self.mode, value="wifi").pack(anchor="w", padx=8, pady=2)
        self.combo = ttk.Combobox(f1, textvariable=self.addr, font=("Segoe UI", 11))
        self.combo.pack(fill="x", padx=28, pady=2)
        self.combo.bind("<Key>", lambda e: setattr(self, "auto", False))
        ttk.Radiobutton(f1, text="USB cable (needs USB debugging on the phone)",
                        variable=self.mode, value="usb").pack(anchor="w", padx=8, pady=(6, 2))

        f2 = ttk.LabelFrame(root, text="2. Picture")
        f2.pack(fill="x", **pad)
        row = ttk.Frame(f2)
        row.pack(fill="x", padx=8, pady=4)
        ttk.Label(row, text="Rotate:").pack(side="left")
        ttk.Combobox(row, textvariable=self.rot, values=list(ROTATIONS), width=5,
                     state="readonly").pack(side="left", padx=6)
        ttk.Checkbutton(row, text="Mirror", variable=self.mirror).pack(side="left", padx=6)
        ttk.Checkbutton(row, text="Flip upside-down", variable=self.flip).pack(side="left", padx=6)
        ttk.Checkbutton(f2, text="Show preview here", variable=self.preview).pack(anchor="w", padx=8)

        self.btn = ttk.Button(root, text="Start", command=self.toggle)
        self.btn.pack(fill="x", padx=12, pady=8, ipady=6)
        ttk.Label(root, textvariable=self.status, wraplength=440,
                  justify="left").pack(fill="x", padx=12)

        box = tk.Frame(root, width=320, height=190, bg="black")
        box.pack(pady=10)
        box.pack_propagate(False)
        self.pv = tk.Label(box, bg="black", fg="gray", text="preview")
        self.pv.pack(expand=True)

        for v in (self.mode, self.addr, self.rot, self.mirror, self.flip, self.preview):
            v.trace_add("write", self.sync)
        self.mode.trace_add("write", self.mode_changed)
        self.sync()
        self.mode_changed()

        self.disc = Discovery()
        self.disc.start()
        self.refresh_devices()
        root.protocol("WM_DELETE_WINDOW", self.close)

    def sync(self, *_):
        self.cfg.update(mode=self.mode.get(), addr=self.addr.get(), rot=self.rot.get(),
                        mirror=self.mirror.get(), flip=self.flip.get(),
                        preview=self.preview.get())

    def mode_changed(self, *_):
        self.combo.configure(state="disabled" if self.mode.get() == "usb" else "normal")

    def refresh_devices(self):
        devs = self.disc.devices()
        self.combo["values"] = devs
        if devs and (self.auto or not self.addr.get().strip()):
            if self.addr.get() != devs[0]:
                self.addr.set(devs[0])
            self.auto = True
        self.root.after(1000, self.refresh_devices)

    def show_preview(self, b64):
        try:
            img = self.tk.PhotoImage(data=b64)
            self.pv.configure(image=img, text="")
            self.pv.image = img
        except Exception:
            pass

    def clear_preview(self):
        self.pv.configure(image="", text="preview")
        self.pv.image = None

    def toggle(self):
        if self.streamer and self.streamer.is_alive() and not self.streamer.stop.is_set():
            self.streamer.stop.set()
            self.btn.config(text="Start")
            self.status.set("Stopped.")
            self.clear_preview()
            return
        self.sync()
        try:
            with open(CFG_PATH, "w") as f:
                json.dump(self.cfg, f)
        except Exception:
            pass
        self.streamer = Streamer(self)
        self.streamer.start()
        self.btn.config(text="Stop")

    def on_stopped(self, who):
        if who is self.streamer:
            self.btn.config(text="Start")

    def close(self):
        if self.streamer:
            self.streamer.stop.set()
        self.root.destroy()


def main():
    import tkinter as tk
    root = tk.Tk()
    App(root)
    root.mainloop()


if __name__ == "__main__":
    main()
