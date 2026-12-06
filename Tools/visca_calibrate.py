#!/usr/bin/env python3
"""Measures a VISCA camera (PTZOptics) for auto tracking: its angle of view at each zoom
position, and how fast it really pans and tilts at each speed step.

    python3 Tools/visca_calibrate.py 192.168.200.28            # read only: checks the camera answers
    python3 Tools/visca_calibrate.py 192.168.200.28 --move     # measures (moves the camera!)

--move pans, tilts and zooms the camera for about two minutes, then puts it back where it
started. Only run it on a camera that is NOT on Live or Next. Needs the camera's
snapshot.jpg without a login (otherwise it reads the camera's RTSP sub-stream), numpy and OpenCV. Writes the results as JSON beside this script.

Angle of view: at each zoom position the camera pans a few counts and the picture's shift
is measured (phase correlation on two snapshots): counts across the whole frame = counts
moved x picture width / pixels shifted. Kept in pan counts, the camera's own unit, so it
doesn't depend on how many counts make a degree.

Speed: at each speed step the camera is driven and its position read twice while moving,
after it has had time to reach speed.
"""
import json, os, socket, sys, threading, time, urllib.error, urllib.request

import cv2
import numpy as np

IP = sys.argv[1] if len(sys.argv) > 1 else ""
MOVE = "--move" in sys.argv
PORT = 1259
COUNTS_PER_DEG = 14.4          # the app's assumption for PTZOptics (0x0990 counts = 170 degrees)

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)


def tx(b):
    sock.sendto(bytes(b), (IP, PORT))


def flush():
    sock.settimeout(0.01)
    try:
        while True:
            sock.recv(256)
    except OSError:
        pass


def inquire(b, n, tries=3):
    """Asks, and returns the first reply of n bytes (y0 50 ... FF)."""
    for _ in range(tries):
        flush()
        tx(b)
        end = time.time() + 0.6
        sock.settimeout(0.6)
        while time.time() < end:
            try:
                r = sock.recv(256)
            except OSError:
                break
            if len(r) == n and r[1] == 0x50:
                return r
    raise RuntimeError(f"no answer to {bytes(b).hex(' ')}")


def nib(bs, signed=True):
    v = 0
    for x in bs:
        v = (v << 4) | (x & 0x0F)
    return v - 0x10000 if signed and v >= 0x8000 else v


def nibbles(v):
    v &= 0xFFFF
    return [(v >> 12) & 0xF, (v >> 8) & 0xF, (v >> 4) & 0xF, v & 0xF]


def pan_tilt():
    r = inquire([0x81, 0x09, 0x06, 0x12, 0xFF], 11)
    return nib(r[2:6]), nib(r[6:10])


def zoom():
    r = inquire([0x81, 0x09, 0x04, 0x47, 0xFF], 7)
    return nib(r[2:6], signed=False)


def go(pan, tilt, speed=0x0C):
    tx([0x81, 0x01, 0x06, 0x02, speed, min(speed, 0x14)] + nibbles(pan) + nibbles(tilt) + [0xFF])


def go_zoom(z):
    tx([0x81, 0x01, 0x04, 0x47] + nibbles(z) + [0xFF])


def drive(ps, ts, p, t):
    tx([0x81, 0x01, 0x06, 0x01, ps, ts, p, t, 0xFF])


def stop():
    for _ in range(2):
        drive(1, 1, 3, 3)
        time.sleep(0.05)


def settle(read, timeout=8):
    """Waits until two reads a quarter second apart agree."""
    last = None
    end = time.time() + timeout
    while time.time() < end:
        now = read()
        if now == last:
            return now
        last = now
        time.sleep(0.25)
    return last


class Stream:
    """The camera's RTSP sub-stream, read continuously so a frame is always current."""
    def __init__(self):
        self.cap = cv2.VideoCapture(f"rtsp://{IP}:554/2", cv2.CAP_FFMPEG)
        self.frame, self.at = None, 0.0
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while True:
            ok, f = self.cap.read()
            if ok:
                self.frame, self.at = f, time.time()

    def grab(self):
        asked = time.time()
        end = asked + 5
        while time.time() < end:
            if self.frame is not None and self.at > asked + 0.3:   # past anything buffered
                return cv2.cvtColor(self.frame, cv2.COLOR_BGR2GRAY)
            time.sleep(0.05)
        raise RuntimeError("no picture from the RTSP stream")


stream = None


def snapshot():
    global stream
    if stream is None:
        try:
            with urllib.request.urlopen(f"http://{IP}/snapshot.jpg", timeout=4) as r:
                img = cv2.imdecode(np.frombuffer(r.read(), np.uint8), cv2.IMREAD_GRAYSCALE)
            if img is not None:
                return img
        except urllib.error.HTTPError:
            pass
        stream = Stream()
        print("  (snapshot.jpg wants a login: using the RTSP sub-stream)")
    return stream.grab()


def shift(a, b):
    """Horizontal shift from a to b in pixels, and how sure (0 to 1)."""
    fa, fb = np.float32(a), np.float32(b)
    win = cv2.createHanningWindow(fa.shape[::-1], cv2.CV_32F)
    (dx, dy), resp = cv2.phaseCorrelate(fa, fb, win)
    return dx, dy, resp


def main():
    if not IP:
        sys.exit(__doc__)
    p0, t0 = pan_tilt()
    z0 = zoom()
    img = snapshot()
    print(f"{IP}: pan {p0} tilt {t0} zoom {z0} (counts); snapshot {img.shape[1]}x{img.shape[0]}")
    if not MOVE:
        print("Read only. Add --move to measure (moves the camera, then puts it back).")
        return
    width = img.shape[1]
    out = {"ip": IP, "start": {"pan": p0, "tilt": t0, "zoom": z0}, "fov": [], "pan_speed": [], "tilt_speed": []}
    try:
        # Angle of view across the zoom range.
        for z in [0, 2048, 4096, 6144, 8192, 10240, 12288, 14336, 16384]:
            go(p0, t0)
            go_zoom(z)
            settle(zoom)
            settle(pan_tilt)
            time.sleep(0.8)                         # focus and exposure settle
            guess = 58 * (1 / 20) ** (z / 16384)    # degrees: the app's old model, to pick a move size
            counts = max(2, round(guess * 0.12 * COUNTS_PER_DEG))
            results = []
            for sign in (1, -1):
                a = snapshot()
                pa, _ = settle(pan_tilt)
                go(p0 + sign * counts, t0, speed=0x04)
                pb, _ = settle(pan_tilt)
                time.sleep(0.6)
                b = snapshot()
                dx, dy, resp = shift(a, b)
                moved = pb - pa
                if resp > 0.05 and abs(dx) > 3 and moved != 0:
                    results.append(abs(moved) * width / abs(dx))
                print(f"  zoom {z:5}: moved {moved:+4} counts, picture shifted {dx:+7.1f} px (sure {resp:.2f})")
                go(p0, t0, speed=0x04)
                settle(pan_tilt)
                time.sleep(0.4)
            if results:
                fc = sum(results) / len(results)
                out["fov"].append({"zoom": z, "fov_counts": round(fc, 1), "fov_deg": round(fc / COUNTS_PER_DEG, 2)})
                print(f"  zoom {z:5}: angle of view {fc / COUNTS_PER_DEG:6.2f} deg ({fc:.0f} counts)")
            else:
                print(f"  zoom {z:5}: couldn't measure (too little detail in the picture?)")

        # Pan and tilt speed at each step, at wide zoom, alternating direction to stay near home.
        go_zoom(0)
        settle(zoom)
        go(p0, t0)
        settle(pan_tilt)
        for i, step in enumerate([1, 2, 3, 4, 5, 6, 8, 10, 12, 16, 20, 24]):
            window = 1.2 if step <= 4 else (0.6 if step <= 10 else 0.25)
            d = 0x02 if i % 2 == 0 else 0x01
            drive(step, 1, d, 3)
            time.sleep(0.35)                         # reach speed
            pa, _ = pan_tilt(); ta = time.time()
            time.sleep(window)
            pb, _ = pan_tilt(); tb = time.time()
            stop()
            v = abs(pb - pa) / (tb - ta)
            out["pan_speed"].append({"step": step, "counts_per_s": round(v, 1), "deg_per_s": round(v / COUNTS_PER_DEG, 2)})
            print(f"  pan  step {step:2}: {v / COUNTS_PER_DEG:6.2f} deg/s")
            go(p0, t0, speed=0x10)
            settle(pan_tilt)
        for i, step in enumerate([1, 2, 3, 4, 6, 8, 12, 16, 20]):
            window = 1.0 if step <= 4 else (0.5 if step <= 8 else 0.25)
            d = 0x01 if i % 2 == 0 else 0x02
            drive(1, step, 3, d)
            time.sleep(0.35)
            _, ta_ = pan_tilt(); ta = time.time()
            time.sleep(window)
            _, tb_ = pan_tilt(); tb = time.time()
            stop()
            v = abs(tb_ - ta_) / (tb - ta)
            out["tilt_speed"].append({"step": step, "counts_per_s": round(v, 1), "deg_per_s": round(v / COUNTS_PER_DEG, 2)})
            print(f"  tilt step {step:2}: {v / COUNTS_PER_DEG:6.2f} deg/s")
            go(p0, t0, speed=0x10)
            settle(pan_tilt)
    finally:
        stop()
        go(p0, t0, speed=0x0C)
        go_zoom(z0)
        settle(pan_tilt)
        settle(zoom)
        print(f"Back where it started: pan {p0} tilt {t0} zoom {z0}.")
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), f"visca_calibration_{IP.replace('.', '_')}.json")
    with open(path, "w") as f:
        json.dump(out, f, indent=1)
    print("Saved", path)


if __name__ == "__main__":
    main()
