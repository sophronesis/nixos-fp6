#!/usr/bin/env python3
"""fp6-record: record accelerometer, gyroscope and the back cameras until ctrl+c.

usage: fp6-record NAME [--size WxH] [--fps N] [--codec h264|jpeg] [--qp N]
                       [--focus once|auto|0-100] [--no-gps] [--imu-rate HZ]
                       [--cams wide,main] [--quality Q] [--delay S]

waits --delay seconds (default 5), creates ./YYYYMMDD_HHMM_NAME/ and records
into it until ctrl+c:

  imu/accel.csv     t_ns,x,y,z      m/s^2, raw SSC axes
  imu/gyro.csv      t_ns,x,y,z      rad/s, raw SSC axes
  cam_wide/video.mkv                ultra-wide OV13B10 (camera@36), H.264
  cam_wide/data.csv frame,t_ns,pts_ns   row k = video frame k (decode order
                                    = display order, no B-frames)
  cam_wide/lens.csv t_ns,focus_absolute,percent   focus motor position, a
                                    row whenever it moves (polled at 20 Hz)
  cam_main/...                      main IMX896 (camera@1a)
  gps/fix.csv       t_ns,utc_time,lat,lon,alt_m   ModemManager gps-raw fixes
  gps/nmea.log      "t_ns sentence" per new NMEA sentence
  meta.json         settings, clock anchors, per-stream counts and rates

--codec jpeg writes cam_*/<t_ns>.jpg + data.csv t_ns,filename instead (the
old layout; ~10x the disk bandwidth of h264).

every t_ns is CLOCK_MONOTONIC in nanoseconds, so all streams share one clock.
camera t_ns is the kernel's V4L2 buffer timestamp (libcamera SensorTimestamp);
the mkv carries the same instants as its frame timestamps (pts_ns, relative to
the pipeline start), so t_ns = pts_ns + a constant per recording.
imu t_ns is the host time each sample line ARRIVED (ssccli/libssc do not pass
the DSP's 19.2 MHz sample timestamp on yet), so it carries the DSP's batching
jitter - resample against the nominal rate before trusting it for fusion.

--focus: the soft-ISP autofocus defaults to continuous - a sweep at start
(~0.9 s of blurry frames) and a new one whenever sharpness drifts >30%,
which also shifts the intrinsics a little. "once" (default) lets the start
sweep run, then locks the lens where it settled (meta.json: focus.locked,
from that t_ns on the focus is fixed). "auto" leaves continuous AF on. a
number fixes the lens from the first frame, in percent of the motor's
travel (0-100, NOT dioptres like libcamera documents LensPosition).

gps: ModemManager's gps-raw + gps-nmea are switched on for the recording
(D-Bus signals, refresh 0 = every update) and the previous location setup
is put back on exit (not after a second, hard ctrl+c). t_ns is the host
arrival of the D-Bus signal; utc_time is the receiver's. a cold start needs
open sky and can take minutes - start early, or the dataset has no fix.

h264 runs on the iris hardware encoder (v4l2h264enc) at a fixed QP: its rate
control ignores video_bitrate (20 Mbit/s asked, ~135 measured), a fixed QP
bounds the quality instead. 1920x1080 at --qp 28 is ~1.4 MB/s on a dark,
noisy scene, ~0.3 MB/s at 32.

only one camera may stream at a time: libcamera's simple pipeline routes both
sensors through the same CSID (msm_csid0), so the second one fails
Camera::configure() with EBUSY. the first camera in --cams wins; the other is
logged as unavailable and the recording goes on without it.

the sensors run their mode's native rate whatever is asked (the simple
pipeline ignores FrameDurationLimits), so frames are thinned to --fps by
sensor timestamp before encoding. that caps the rate per size: ov13b10 has a
binned 1364x768 mode at ~120 fps (so <= 1280x720 can do 60) and 4160x2340 at
~30 fps, which every bigger size (1920x1080 too) is cropped from - 1080p is
30 fps at most on both cameras.
"""

import argparse
import fcntl
import json
import os
import queue
import re
import signal
import struct
import subprocess
import sys
import threading
import time

import gi

gi.require_version("Gst", "1.0")
gi.require_version("GstApp", "1.0")
from gi.repository import GLib, Gst, GstApp  # noqa: E402,F401

SSCCLI = os.environ.get("FP6_RECORD_SSCCLI", "ssccli")
CAMERAS = {
    "wide": "/base/soc@0/cci@ac15000/i2c-bus@1/camera@36",
    "main": "/base/soc@0/cci@ac15000/i2c-bus@0/camera@1a",
}
XYZ = re.compile(r"X=(\S+) Y=(\S+) Z=(\S+)")
LENS = {"wide": "dw9714", "main": "dw9784"}  # focus motor (VCM) driver per camera
V4L2_CID_FOCUS_ABSOLUTE = 0x009A090A
VIDIOC_G_CTRL = 0xC008561B     # _IOWR('V', 27, struct v4l2_control)
VIDIOC_QUERYCTRL = 0xC0445624  # _IOWR('V', 36, struct v4l2_queryctrl)
QUERYCTRL = "II32siiiiI2I"     # struct v4l2_queryctrl, 68 bytes
MM = "org.freedesktop.ModemManager1"
MM_LOC = MM + ".Modem.Location"
LOC_GPS_RAW, LOC_GPS_NMEA = 2, 4


def log(msg):
    print(f"[fp6-record {time.strftime('%H:%M:%S')}] {msg}", flush=True)


class Writer(threading.Thread):
    """disk writes off the capture threads: a slow card must neither shift the
    imu arrival timestamps nor stall the camera's streaming thread. bounded
    queues drop (and count) instead of growing without limit."""

    def __init__(self, write, maxsize=0):
        super().__init__(daemon=True)
        self.q = queue.Queue(maxsize)
        self.write = write
        self.dropped = 0

    def put(self, item):
        try:
            self.q.put_nowait(item)
            return True
        except queue.Full:
            self.dropped += 1
            return False

    def run(self):
        while (item := self.q.get()) is not None:
            self.write(item)

    def finish(self):
        backlog = self.q.qsize()
        if backlog > 50:
            log(f"flushing {backlog} queued items to disk...")
        self.q.put(None)  # blocking put: the end marker must get in
        self.join()


class Imu:
    """one ssccli process per sensor; each line becomes t_ns,x,y,z."""

    def __init__(self, sensor, path, rate):
        self.sensor, self.path, self.rate = sensor, path, rate
        self.count = 0
        self.actual_rate = None
        self.first = self.last = None
        self.proc = None
        self.thread = None
        self.f = open(path, "w")
        self.f.write("t_ns,x,y,z\n")
        self.writer = Writer(self.f.write)

    def start(self):
        # own session: the terminal's ctrl+c reaches only us, and we stop the
        # children in order. stdbuf -oL: one line per sample, not 4 KiB blocks,
        # or the arrival timestamps would clump into pipe-buffer bursts.
        self.proc = subprocess.Popen(
            ["stdbuf", "-oL", SSCCLI, "--sensor", self.sensor,
             "--rate", str(self.rate), "--timeout", str(10 * 365 * 86400)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            bufsize=1, start_new_session=True)
        self.writer.start()
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()

    def _read(self):
        for line in self.proc.stdout:
            t = time.monotonic_ns()
            m = XYZ.search(line)
            if m:
                self.writer.put(f"{t},{m.group(1)},{m.group(2)},{m.group(3)}\n")
                self.count += 1
                if self.first is None:
                    self.first = t
                self.last = t
            elif line.startswith("Sample rate"):
                self.actual_rate = float(line.split()[2])
                log(f"{self.sensor}: {line.strip()}")

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        if self.thread:
            self.thread.join(3)
        self.writer.finish()
        self.f.close()
        err = self.proc.stderr.read().strip() if self.proc else ""
        if self.count == 0 and err:
            log(f"{self.sensor}: no samples, ssccli said: {err[-300:]}")

    def summary(self):
        dur = (self.last - self.first) / 1e9 if self.count > 1 else 0
        return {
            "file": os.path.relpath(self.path, os.path.dirname(os.path.dirname(self.path))),
            "requested_rate_hz": self.rate,
            "dsp_rate_hz": self.actual_rate,
            "samples": self.count,
            "mean_rate_hz": round((self.count - 1) / dur, 2) if dur else None,
            "timestamps": "host arrival, CLOCK_MONOTONIC ns",
        }


class Lens:
    """a camera's focus motor, read straight from its v4l2 subdev. libcamera
    owns and drives it; reading focus_absolute beside it is harmless."""

    def __init__(self, driver):
        self.driver = driver
        self.fd = None
        base = "/sys/class/video4linux"
        for d in sorted(os.listdir(base)):
            try:
                with open(f"{base}/{d}/name") as f:
                    if not f.read().startswith(driver):
                        continue
                fd = os.open(f"/dev/{d}", os.O_RDONLY)
            except OSError:
                continue
            q = bytearray(struct.pack(QUERYCTRL, V4L2_CID_FOCUS_ABSOLUTE, 0, b"", 0, 0, 0, 0, 0, 0, 0))
            try:
                fcntl.ioctl(fd, VIDIOC_QUERYCTRL, q)
            except OSError:
                os.close(fd)
                continue
            self.min, self.max = struct.unpack(QUERYCTRL, q)[3:5]
            self.fd = fd
            break
        if self.fd is None:
            raise OSError(f"no {driver} focus motor subdev")

    def read(self):
        c = bytearray(struct.pack("Ii", V4L2_CID_FOCUS_ABSOLUTE, 0))
        fcntl.ioctl(self.fd, VIDIOC_G_CTRL, c)
        return struct.unpack("Ii", c)[1]

    def percent(self, v):
        return 100.0 * (v - self.min) / (self.max - self.min)

    def close(self):
        os.close(self.fd)


class Gps:
    """GNSS from the modem through ModemManager: gps-raw + gps-nmea with D-Bus
    signals for the recording, the previous location setup put back after."""

    def __init__(self, outdir):
        self.outdir = outdir
        self.proxy = self.handler = self.prev = self.error = None
        self.fixes = self.sentences = 0
        self.t0 = self.first_fix_ns = None
        self.last_raw = None
        self.last_nmea = {}
        self.fix_f = self.nmea_f = None

    def start(self):
        self.t0 = time.monotonic_ns()
        try:
            gi.require_version("Gio", "2.0")
            from gi.repository import Gio
            bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
            om = Gio.DBusProxy.new_sync(bus, Gio.DBusProxyFlags.NONE, None, MM,
                                        "/org/freedesktop/ModemManager1",
                                        "org.freedesktop.DBus.ObjectManager", None)
            objs = om.call_sync("GetManagedObjects", None, Gio.DBusCallFlags.NONE,
                                5000, None).unpack()[0]
            path = next((o for o, ifaces in sorted(objs.items()) if MM_LOC in ifaces), None)
            if path is None:
                raise RuntimeError("no modem with a location interface (ModemManager down?)")
            p = Gio.DBusProxy.new_sync(bus, Gio.DBusProxyFlags.NONE, None, MM, path, MM_LOC, None)
            caps = p.get_cached_property("Capabilities").unpack()
            if not caps & LOC_GPS_RAW:
                raise RuntimeError(f"the modem offers no gps-raw (capabilities {caps:#x})")
            self.prev = {"enabled": p.get_cached_property("Enabled").unpack(),
                         "signals": p.get_cached_property("SignalsLocation").unpack(),
                         "refresh_s": p.get_cached_property("GpsRefreshRate").unpack()}
            os.makedirs(self.outdir, exist_ok=True)
            self.fix_f = open(os.path.join(self.outdir, "fix.csv"), "w", buffering=1)
            self.fix_f.write("t_ns,utc_time,lat,lon,alt_m\n")
            self.nmea_f = open(os.path.join(self.outdir, "nmea.log"), "w", buffering=1)
            self.proxy = p
            self.handler = p.connect("g-properties-changed", self._changed)
            want = self.prev["enabled"] | LOC_GPS_RAW | (caps & LOC_GPS_NMEA)
            p.call_sync("SetGpsRefreshRate", GLib.Variant("(u)", (0,)),
                        Gio.DBusCallFlags.NONE, 5000, None)
            p.call_sync("Setup", GLib.Variant("(ub)", (want, True)),
                        Gio.DBusCallFlags.NONE, 10000, None)
            log("gps: on (ModemManager gps-raw + nmea); a cold start wants open sky and minutes")
        except Exception as e:  # noqa: BLE001 - any failure: record without gps
            self.error = e.message if isinstance(e, GLib.Error) else str(e)
            log(f"gps: UNAVAILABLE - {self.error}")
            self.stop()

    def _changed(self, proxy, changed, invalidated):
        loc = changed.unpack().get("Location")
        if not loc:
            return
        t = time.monotonic_ns()
        raw = loc.get(LOC_GPS_RAW)
        if raw and raw != self.last_raw:
            self.last_raw = raw
            self.fix_f.write(f"{t},{raw.get('utc-time', '')},{raw.get('latitude', '')},"
                             f"{raw.get('longitude', '')},{raw.get('altitude', '')}\n")
            self.fixes += 1
            if self.first_fix_ns is None:
                self.first_fix_ns = t
                log(f"gps: first fix after {(t - self.t0) / 1e9:.1f} s")
        for line in (loc.get(LOC_GPS_NMEA) or "").splitlines():
            line = line.strip()
            key = line.split(",", 1)[0]
            if line.startswith("$") and self.last_nmea.get(key) != line:
                self.last_nmea[key] = line
                self.nmea_f.write(f"{t} {line}\n")
                self.sentences += 1

    def stop(self):
        if self.proxy is not None and self.handler is not None:
            self.proxy.disconnect(self.handler)
            self.handler = None
        if self.proxy is not None and self.prev is not None:
            try:
                self.proxy.call_sync("Setup", GLib.Variant("(ub)", (self.prev["enabled"], self.prev["signals"])),
                                     0, 10000, None)
                self.proxy.call_sync("SetGpsRefreshRate", GLib.Variant("(u)", (self.prev["refresh_s"],)),
                                     0, 5000, None)
            except GLib.Error as e:
                log(f"gps: could not restore the location setup {self.prev}: {e.message}")
            self.prev["restored"] = True
        for f in (self.fix_f, self.nmea_f):
            if f:
                f.close()
        self.fix_f = self.nmea_f = None
        if self.error:  # don't leave an empty gps dir behind
            for f in ("fix.csv", "nmea.log"):
                try:
                    os.remove(os.path.join(self.outdir, f))
                except OSError:
                    pass
            try:
                os.rmdir(self.outdir)
            except OSError:
                pass

    def summary(self):
        return {
            "source": "ModemManager Modem.Location gps-raw + gps-nmea (D-Bus signals, refresh 0)",
            "fixes": self.fixes,
            "nmea_sentences": self.sentences,
            "first_fix_after_s": round((self.first_fix_ns - self.t0) / 1e9, 1) if self.first_fix_ns else None,
            "previous_setup": self.prev,
            "error": self.error,
            "timestamps": "host arrival of the D-Bus signal, CLOCK_MONOTONIC ns; utc_time is the receiver's",
        }


H264_RATES = (15, 30, 60, 120)  # the iris encoder refuses other caps framerates (29/1 too)


def h264_level(width, height, fps):
    """smallest H.264 level whose frame size and macroblock rate fit."""
    mbs = ((width + 15) // 16) * ((height + 15) // 16)
    for level, max_fs, max_mbps in (("4.2", 8704, 522240), ("5.1", 36864, 983040),
                                    ("5.2", 36864, 2073600), ("6.0", 139264, 4177920)):
        if mbs <= max_fs and mbs * fps <= max_mbps:
            return level
    return "6.2"


class Camera:
    """libcamerasrc -> h264 (iris) -> cam_*/video.mkv + one csv row per frame,
    or -> jpeg, one file per frame named by sensor timestamp."""

    def __init__(self, key, outdir, width, height, fps, codec, quality, qp, focus):
        self.key, self.outdir, self.codec, self.focus = key, outdir, codec, focus
        self.locked = None
        self.lens = self.lens_f = None
        self.lens_last = None
        self.lens_moved_ns = None
        try:
            self.lens = Lens(LENS[key])
        except OSError as e:
            log(f"cam_{key}: no focus motor readout ({e})"
                + ("; --focus once falls back to auto" if focus == "once" else ""))
        self.count = 0
        self.first = self.last = None
        self.lat = []  # arrival - sensor timestamp, ns (sanity check of the clock math)
        self.failed = None
        self.running = False
        self.csv = None
        if codec == "jpeg":
            # ~1.5 s of frames may queue up behind a slow card before frames drop
            self.writer = Writer(self._write_jpeg, maxsize=max(8, int(fps * 1.5)))
        else:
            # csv rows only: never drop one, or rows stop matching video frames
            self.writer = Writer(self._write_row)
        # libcamerasrc reads a fixed framerate from the caps and clamps it to
        # the sensor's frame duration limits: 30/1 comes back as 29/1 (min
        # frame time ~33.5 ms), which a fixed 30/1 capsfilter then refuses -
        # not-negotiated, the source stops, no bus error. a range is no fixed
        # fraction, so libcamerasrc falls back to 30 fps, clamps to the max
        # and the range accepts that. below the max, ask for the exact rate.
        rate = f"[1/1,{fps}/1]" if fps >= 30 else f"{fps}/1"
        # a fixed focus goes in from the first request; "once" and "auto" leave
        # the IPA's continuous AF on (once locks it later, see _poll_lens)
        af = "" if focus in ("once", "auto") else f"af-mode=manual lens-position={float(focus)} "
        desc = (
            f'libcamerasrc name=src camera-name="{CAMERAS[key]}" {af}'
            f"! video/x-raw,width={width},height={height},framerate={rate} "
            "! queue name=q max-size-buffers=4 leaky=downstream "
        )
        if codec == "jpeg":
            desc += (f"! videoconvert ! jpegenc quality={quality} "
                     "! appsink name=sink emit-signals=true sync=false max-buffers=8 drop=true")
        else:
            # the encoder takes 15/30/60/120 only: claim the next one up. it
            # only feeds the encoder's bookkeeping - with rate control off
            # nothing is sized by it, and the mkv keeps the real timestamps.
            self.enc_fps = next((r for r in H264_RATES if r >= fps), H264_RATES[-1])
            ctrls = ("controls,frame_level_rate_control_enable=0,"
                     f"h264_i_frame_qp_value={qp},h264_p_frame_qp_value={qp}")
            self.level = h264_level(width, height, self.enc_fps)
            desc += (
                "! videoconvert n-threads=4 ! video/x-raw,format=NV12 "
                f'! capssetter caps="video/x-raw,framerate={self.enc_fps}/1" '
                f'! v4l2h264enc name=enc extra-controls="{ctrls}" '
                f"! video/x-h264,profile=(string)high,level=(string){self.level} "
                "! h264parse ! matroskamux "
                # up to 64 MiB of encoded video may wait out a card stall
                "! queue max-size-buffers=0 max-size-time=0 max-size-bytes=67108864 "
                f'! filesink location="{os.path.join(outdir, "video.mkv")}"'
            )
        self.pipeline = Gst.parse_launch(desc)
        # the simple pipeline ignores FrameDurationLimits: the sensor runs its
        # mode's own rate (ov13b10: ~30 fps from 4160x2340 at 1080p, ~120 from
        # 1364x768 at 720p). thin the stream to --fps by sensor timestamp
        # before the encoder.
        self.min_gap = int(1e9 / fps * 0.9)
        self.last_kept = None
        self.seen = self.kept = 0
        self.seen_first = self.seen_last = None
        self.pipeline.get_by_name("q").get_static_pad("sink").add_probe(
            Gst.PadProbeType.BUFFER, self._decimate)
        if codec == "jpeg":
            self.pipeline.get_by_name("sink").connect("new-sample", self._on_sample)
        else:
            # every buffer reaching the encoder becomes one video frame (no
            # B-frames, no frame skipping), so its stamp is that frame's row
            self.pipeline.get_by_name("enc").get_static_pad("sink").add_probe(
                Gst.PadProbeType.BUFFER, self._on_encode)
        bus = self.pipeline.get_bus()
        bus.add_signal_watch()
        bus.connect("message::error", self._on_error)
        bus.connect("message::state-changed", self._on_state)

    def start(self):
        os.makedirs(self.outdir, exist_ok=True)
        self.csv = open(os.path.join(self.outdir, "data.csv"), "w", buffering=1)
        self.csv.write("t_ns,filename\n" if self.codec == "jpeg" else "frame,t_ns,pts_ns\n")
        self.writer.start()
        if self.lens:
            self.lens_f = open(os.path.join(self.outdir, "lens.csv"), "w", buffering=1)
            self.lens_f.write("t_ns,focus_absolute,percent\n")
            GLib.timeout_add(50, self._poll_lens)
        if self.pipeline.set_state(Gst.State.PLAYING) == Gst.StateChangeReturn.FAILURE:
            self._fail("could not start the pipeline")
        GLib.timeout_add_seconds(6, self._watchdog)

    def _poll_lens(self):
        if self.failed or self.lens_f is None:
            return False
        try:
            v = self.lens.read()
        except OSError:
            return True
        now = time.monotonic_ns()
        if v != self.lens_last:
            self.lens_last, self.lens_moved_ns = v, now
            self.lens_f.write(f"{now},{v},{self.lens.percent(v):.2f}\n")
        if self.focus == "once" and self.locked is None and self.first is not None:
            # the start sweep ends ~1 s in; a lens that has not moved for
            # 0.6 s is done (sweep steps hold ~0.15 s). give up waiting at 5 s.
            age = (now - self.first) / 1e9
            if (age >= 1.0 and now - self.lens_moved_ns >= 600_000_000) or age >= 5.0:
                pct = self.lens.percent(v)
                src = self.pipeline.get_by_name("src")
                Gst.util_set_object_arg(src, "af-mode", "manual")
                Gst.util_set_object_arg(src, "lens-position", f"{pct:.3f}")
                self.locked = {"t_ns": now, "after_first_frame_s": round(age, 2),
                               "focus_absolute": v, "percent": round(pct, 2)}
                log(f"cam_{self.key}: focus locked at {pct:.1f}% ({v}/{self.lens.max}) after {age:.1f} s")
        return True

    def _watchdog(self):
        # a caps mismatch stops the source without any error message
        if self.count == 0 and not self.failed:
            self._fail("no frames 6 s after start (size/fps not supported?)")
        return False

    def _on_state(self, bus, msg):
        if msg.src is self.pipeline:
            _, new, _ = msg.parse_state_changed()
            if new == Gst.State.PLAYING and not self.running:
                self.running = True
                log(f"cam_{self.key}: streaming")

    def _on_error(self, bus, msg):
        err, dbg = msg.parse_error()
        self._fail(f"{err.message} ({dbg.splitlines()[-1] if dbg else ''})")

    def _fail(self, why):
        if self.failed:
            return
        self.failed = why
        log(f"cam_{self.key}: UNAVAILABLE - {why}")
        GLib.idle_add(lambda: self.pipeline.set_state(Gst.State.NULL) and False)

    def _decimate(self, pad, info):
        pts = info.get_buffer().pts
        self.seen += 1
        if pts != Gst.CLOCK_TIME_NONE:
            if self.seen_first is None:
                self.seen_first = pts
            self.seen_last = pts
        if pts == Gst.CLOCK_TIME_NONE or self.last_kept is None or pts - self.last_kept >= self.min_gap:
            self.last_kept = pts
            self.kept += 1
            return Gst.PadProbeReturn.OK
        return Gst.PadProbeReturn.DROP

    def _stamp(self, pts):
        now = time.monotonic_ns()
        if pts == Gst.CLOCK_TIME_NONE:
            return now  # no clock, no sensor timestamp - fall back to arrival
        # libcamerasrc sets pts = SensorTimestamp - (monotonic base time);
        # with the default monotonic system clock that inverts to this
        t = pts + self.pipeline.get_base_time()
        self.lat.append(now - t)
        return t

    def _counted(self, t):
        self.count += 1
        if self.first is None:
            self.first = t
        self.last = t

    def _on_encode(self, pad, info):
        pts = info.get_buffer().pts
        t = self._stamp(pts)
        self.writer.put((self.count, t, -1 if pts == Gst.CLOCK_TIME_NONE else pts))
        self._counted(t)
        return Gst.PadProbeReturn.OK

    def _write_row(self, item):
        self.csv.write("%d,%d,%d\n" % item)

    def _on_sample(self, sink):
        sample = sink.emit("pull-sample")
        buf = sample.get_buffer()
        t = self._stamp(buf.pts)
        ok, info = buf.map(Gst.MapFlags.READ)
        if ok:
            try:
                data = bytes(info.data)
            finally:
                buf.unmap(info)
            if self.writer.put((t, data)):
                self._counted(t)
        return Gst.FlowReturn.OK

    def _write_jpeg(self, item):
        t, data = item
        name = f"{t}.jpg"
        with open(os.path.join(self.outdir, name), "wb") as f:
            f.write(data)
        self.csv.write(f"{t},{name}\n")

    def stop(self):
        if self.codec == "h264" and self.running and not self.failed:
            # EOS lets matroskamux write its index and duration; without it
            # the file still plays, but cannot seek
            self.pipeline.send_event(Gst.Event.new_eos())
            msg = self.pipeline.get_bus().timed_pop_filtered(
                10 * Gst.SECOND, Gst.MessageType.EOS | Gst.MessageType.ERROR)
            if msg is None or msg.type != Gst.MessageType.EOS:
                log(f"cam_{self.key}: no clean EOS, video.mkv may lack its index")
        self.pipeline.set_state(Gst.State.NULL)
        if self.lens_f:
            self.lens_f.close()
            self.lens_f = None
        if self.lens:
            self.lens.close()
        if self.writer.is_alive():
            self.writer.finish()
        if self.csv:
            self.csv.close()
        if self.count == 0 and not self.failed:
            self.failed = "no frames"
        if self.failed and self.count == 0:
            # don't leave an empty camera dir behind
            for f in ("data.csv", "video.mkv", "lens.csv"):
                try:
                    os.remove(os.path.join(self.outdir, f))
                except OSError:
                    pass
            try:
                os.rmdir(self.outdir)
            except OSError:
                pass

    def summary(self):
        dur = (self.last - self.first) / 1e9 if self.count > 1 else 0
        lat = sorted(self.lat)
        span = (self.seen_last - self.seen_first) / 1e9 if self.seen_first is not None else 0
        sensor_fps = round((self.seen - 1) / span, 1) if span else None
        s = {
            "dir": f"cam_{self.key}",
            "camera_id": CAMERAS[self.key],
            "codec": self.codec,
            "frames": self.count,
            "mean_fps": round((self.count - 1) / dur, 2) if dur else None,
            "sensor_fps": sensor_fps,
            # frames past --fps thinning that never got encoded (the encoder
            # or the card fell behind and the leaky queue dropped them)
            "dropped_before_encoder": max(0, self.kept - self.count - self.writer.dropped),
            "dropped_disk_too_slow": self.writer.dropped,
            "latency_ms_median": round(lat[len(lat) // 2] / 1e6, 1) if lat else None,
            "error": self.failed if self.count == 0 else None,
            "timestamps": "V4L2 buffer timestamp (libcamera SensorTimestamp), CLOCK_MONOTONIC ns",
            "focus": {"mode": self.focus,
                      "motor": f"{self.lens.driver} focus_absolute {self.lens.min}-{self.lens.max}"
                      if self.lens else None,
                      "locked": self.locked},
        }
        if self.codec == "h264" and self.count:
            s["video"] = {"file": "video.mkv", "encoder": "v4l2h264enc (iris)",
                          "caps_fps": self.enc_fps, "level": self.level,
                          "bytes": os.path.getsize(os.path.join(self.outdir, "video.mkv"))
                          if os.path.exists(os.path.join(self.outdir, "video.mkv")) else 0,
                          "pts_ns": "mkv frame time (ms resolution there) = t_ns - pts_offset_ns",
                          "pts_offset_ns": self.pipeline.get_base_time()}
        return s


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("name")
    ap.add_argument("--size", default="1920x1080", help="camera frame size (default 1920x1080)")
    ap.add_argument("--fps", type=int, default=30,
                    help="1-120, capped by the sensor mode: 30 at 1920x1080 (and every size above "
                         "1364x768), 60 needs --size 1280x720 or smaller (default 30)")
    ap.add_argument("--codec", choices=("h264", "jpeg"), default="h264",
                    help="h264: one video.mkv per camera (default); jpeg: one file per frame")
    ap.add_argument("--qp", type=int, default=28,
                    help="h264 quantizer 1-51, lower = better and bigger (default 28, "
                         "~1.4 MB/s at 1080p30; 24 is ~3x that, 32 ~1/4)")
    ap.add_argument("--quality", type=int, default=85, help="jpeg quality (--codec jpeg, default 85)")
    ap.add_argument("--focus", default="once",
                    help="once: autofocus at start, then lock (default); auto: continuous AF; "
                         "0-100: fixed lens position, percent of the motor's travel")
    ap.add_argument("--no-gps", action="store_true", help="don't record gps")
    ap.add_argument("--imu-rate", type=int, default=500,
                    help="accel+gyro rate in Hz, rounded up by the DSP (icm4x6xx: 12.5-500)")
    ap.add_argument("--cams", default="wide,main",
                    help="cameras in priority order: wide,main (only one can stream today)")
    ap.add_argument("--delay", type=float, default=5)
    a = ap.parse_args()
    if not re.fullmatch(r"[\w.-]+", a.name):
        ap.error("NAME may only hold letters, digits, '_', '-' and '.'")
    width, height = (int(v) for v in a.size.lower().split("x"))
    if not 1 <= a.fps <= 120:
        ap.error("--fps must be 1-120")
    if not 1 <= a.qp <= 51:
        ap.error("--qp must be 1-51")
    if a.fps > 31 and (width > 1364 or height > 768):
        log(f"warning: {width}x{height} comes from a ~30 fps sensor mode, --fps {a.fps} "
            "will get ~30 (60 fps needs --size 1280x720 or smaller)")
    if a.focus not in ("once", "auto"):
        try:
            if not 0 <= float(a.focus) <= 100:
                raise ValueError
        except ValueError:
            ap.error("--focus must be once, auto or a number 0-100")
    cams = [c for c in a.cams.split(",") if c]
    bad = [c for c in cams if c not in CAMERAS]
    if bad:
        ap.error(f"unknown camera(s) {bad}, pick from {list(CAMERAS)}")

    Gst.init(None)
    for i in range(int(a.delay), 0, -1):
        log(f"starting in {i}...")
        time.sleep(1)
    time.sleep(a.delay - int(a.delay))

    base = time.strftime("%Y%m%d_%H%M") + "_" + a.name
    out, n = base, 2
    while os.path.exists(out):
        out, n = f"{base}_{n}", n + 1
    os.makedirs(os.path.join(out, "imu"))
    log(f"recording into {os.path.abspath(out)} - ctrl+c to stop")

    anchor = {"monotonic_ns": time.monotonic_ns(), "realtime_ns": time.time_ns(),
              "ntp_synced": os.path.exists("/run/systemd/timesync/synchronized")}
    if not anchor["ntp_synced"]:
        log("warning: clock not NTP-synced this boot, the folder name / realtime anchor may be off")

    imus = [Imu("accelerometer", os.path.join(out, "imu", "accel.csv"), a.imu_rate),
            Imu("gyroscope", os.path.join(out, "imu", "gyro.csv"), a.imu_rate)]
    for imu in imus:
        imu.start()
    gps = None
    if not a.no_gps:
        gps = Gps(os.path.join(out, "gps"))
        gps.start()

    loop = GLib.MainLoop()
    cameras = []
    # start cameras one after another: the first one to stream owns the CSID,
    # the next gets its chance only once that is settled
    pending = list(cams)

    def start_next():
        if not pending:
            return False
        key = pending.pop(0)
        try:
            cam = Camera(key, os.path.join(out, f"cam_{key}"), width, height, a.fps,
                         a.codec, a.quality, a.qp, a.focus)
        except GLib.Error as e:
            log(f"cam_{key}: pipeline error {e.message}")
            return bool(pending)
        cameras.append(cam)
        cam.start()
        GLib.timeout_add(1500, start_next)
        return False

    GLib.idle_add(start_next)

    stopping = {"n": 0}

    def on_sigint():
        stopping["n"] += 1
        if stopping["n"] > 1:
            log("second ctrl+c, exiting hard")
            os._exit(130)
        log("ctrl+c - stopping")
        loop.quit()
        return True

    GLib.unix_signal_add(GLib.PRIORITY_HIGH, signal.SIGINT, on_sigint)
    GLib.unix_signal_add(GLib.PRIORITY_HIGH, signal.SIGTERM, on_sigint)

    def status():
        parts = [f"{i.sensor[:5]} {i.count}" for i in imus]
        parts += [f"cam_{c.key} {c.count}" + (f" (-{c.writer.dropped} disk)" if c.writer.dropped else "")
                  + (f" {os.path.getsize(v) / 1e6:.0f}MB"
                     if os.path.exists(v := os.path.join(c.outdir, "video.mkv")) else "")
                  for c in cameras if not c.failed or c.count]
        if gps and not gps.error:
            parts.append(f"gps {gps.fixes} fix {gps.sentences} nmea")
        log("  ".join(parts))
        return True

    GLib.timeout_add_seconds(5, status)
    loop.run()

    for cam in cameras:
        cam.stop()
    for imu in imus:
        imu.stop()
    if gps:
        gps.stop()
    anchor["stop_monotonic_ns"] = time.monotonic_ns()

    meta = {
        "name": a.name,
        "clock": "CLOCK_MONOTONIC ns for every t_ns column",
        "clock_anchor": anchor,
        "camera_request": {"size": f"{width}x{height}", "fps": a.fps, "codec": a.codec,
                           **({"h264_qp": a.qp} if a.codec == "h264" else {"jpeg_quality": a.quality}),
                           "focus": a.focus, "priority": cams},
        "imu_axes": "raw SSC sensor axes (not rotated to the android/device frame)",
        "imu": {"accel": imus[0].summary(), "gyro": imus[1].summary()},
        "cameras": [c.summary() for c in cameras],
        "gps": gps.summary() if gps else None,
    }
    with open(os.path.join(out, "meta.json"), "w") as f:
        json.dump(meta, f, indent=2)
    dur = (anchor["stop_monotonic_ns"] - anchor["monotonic_ns"]) / 1e9
    log(f"done: {dur:.1f} s in {os.path.abspath(out)}")
    for k, s in meta["imu"].items():
        log(f"  {k}: {s['samples']} samples, {s['mean_rate_hz']} Hz")
    for s in meta["cameras"]:
        log(f"  {s['dir']}: {s['frames']} frames, {s['mean_fps']} fps"
            + (f", latency {s['latency_ms_median']} ms" if s["latency_ms_median"] else "")
            + (f", {s['dropped_disk_too_slow']} dropped (disk)" if s["dropped_disk_too_slow"] else "")
            + (f", {s['dropped_before_encoder']} dropped (encoder/disk behind)" if s["dropped_before_encoder"] else "")
            + (f", {s['video']['bytes'] / 1e6:.1f} MB video" if "video" in s else "")
            + (f", focus locked {s['focus']['locked']['percent']}%" if s["focus"]["locked"] else "")
            + (f"  ({s['error']})" if s["error"] else ""))
    if meta["gps"]:
        g = meta["gps"]
        log(f"  gps: {g['error']}" if g["error"] else
            f"  gps: {g['fixes']} fixes, {g['nmea_sentences']} nmea sentences"
            + (f", first fix after {g['first_fix_after_s']} s" if g["first_fix_after_s"] else " (no fix)"))


if __name__ == "__main__":
    sys.exit(main())
