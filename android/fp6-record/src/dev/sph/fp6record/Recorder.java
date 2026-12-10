package dev.sph.fp6record;

import android.content.Context;
import android.graphics.SurfaceTexture;
import android.hardware.Sensor;
import android.hardware.SensorManager;
import android.hardware.camera2.CameraManager;
import android.location.LocationManager;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Process;
import android.os.SystemClock;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.FileWriter;
import java.io.IOException;
import java.io.OutputStreamWriter;
import java.io.Writer;
import java.nio.charset.StandardCharsets;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.List;
import java.util.Locale;

/** one recording: Documents/fp6-record/YYYYMMDD_HHMM_NAME/ with the same
 *  layout as the nixos fp6-record (imu/, cam_ROLE/, gps/, meta.json). */
final class Recorder {
    static final String TAG = "fp6-record";
    static final String VERSION = "0.3";
    private final Context ctx;
    private final Opts o;
    private final List<Cams.Choice> cams;
    final File root;
    File dir;
    private HandlerThread imuThread, gpsThread, flushThread;
    private Handler flushH;
    private int ticks;
    ImuRecorder accel, gyro;
    GpsRecorder gps;
    CameraRecorder cam;
    private String camError;
    private long t0, mono0, wall0;

    Recorder(Context ctx, Opts o, List<Cams.Choice> cams) {
        this.ctx = ctx;
        this.o = o;
        this.cams = cams;
        root = root(ctx);
    }

    /** shared Documents/fp6-record (survives an uninstall, adb can pull it);
     *  the app's own external dir if that is not writable. */
    static File root(Context c) {
        File d = new File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS), "fp6-record");
        if (writable(d)) return d;
        d = new File(c.getExternalFilesDir(null), "fp6-record");
        //noinspection ResultOfMethodCallIgnored
        d.mkdirs();
        return d;
    }

    private static boolean writable(File d) {
        //noinspection ResultOfMethodCallIgnored
        d.mkdirs();
        File p = new File(d, ".probe");
        try {
            new FileOutputStream(p).close();
            //noinspection ResultOfMethodCallIgnored
            p.delete();
            return true;
        } catch (IOException e) {
            return false;
        }
    }

    /** status.txt for scripts: line 1 "recording DIR" / "done DIR" / "error MSG", line 2 the status line */
    static void writeStatus(File root, String first, String second) {
        try (Writer w = new FileWriter(new File(root, "status.txt"))) {
            w.write(first + "\n" + (second == null ? "" : second + "\n"));
        } catch (IOException e) {
            Log.w(TAG, "status.txt: " + e);
        }
    }

    void start(SurfaceTexture preview) throws IOException {
        String base = new SimpleDateFormat("yyyyMMdd_HHmm", Locale.US).format(new Date()) + "_" + o.name;
        dir = new File(root, base);
        for (int n = 2; dir.exists(); n++) dir = new File(root, base + "_" + n);
        File imuDir = new File(dir, "imu");
        if (!imuDir.mkdirs()) throw new IOException("cannot create " + imuDir);
        t0 = SystemClock.elapsedRealtimeNanos();
        mono0 = System.nanoTime();
        wall0 = System.currentTimeMillis();
        Log.i(TAG, "recording into " + dir);

        SensorManager sm = (SensorManager) ctx.getSystemService(Context.SENSOR_SERVICE);
        imuThread = new HandlerThread("imu", Process.THREAD_PRIORITY_URGENT_DISPLAY);
        imuThread.start();
        Handler ih = new Handler(imuThread.getLooper());
        boolean raw = o.imu.equals("raw");
        accel = ImuRecorder.create(sm, "accel", Sensor.TYPE_ACCELEROMETER, Sensor.TYPE_ACCELEROMETER_UNCALIBRATED, raw, o.imuRate);
        gyro = ImuRecorder.create(sm, "gyro", Sensor.TYPE_GYROSCOPE, Sensor.TYPE_GYROSCOPE_UNCALIBRATED, raw, o.imuRate);
        accel.start(imuDir, ih);
        gyro.start(imuDir, ih);

        if (o.gps) {
            gpsThread = new HandlerThread("gps");
            gpsThread.start();
            gps = new GpsRecorder((LocationManager) ctx.getSystemService(Context.LOCATION_SERVICE));
            gps.start(ctx, new File(dir, "gps"), new Handler(gpsThread.getLooper()));
        }

        Cams.Choice c = Cams.find(cams, o.cam);
        if (c == null) {
            camError = "no camera '" + o.cam + "' (have " + Cams.names(cams) + ")";
        } else {
            try {
                cam = new CameraRecorder((CameraManager) ctx.getSystemService(Context.CAMERA_SERVICE), c,
                        new File(dir, "cam_" + c.role), o);
                cam.start(preview);
            } catch (Exception e) {
                camError = e.toString();
                cam = null;
            }
        }
        writeStatus(root, "recording " + dir, status());

        // crash safety: a partial meta.json right away (camera characteristics,
        // options, clock anchors), the csv files pushed to disk every second
        // and fsynced every 5 s, meta.json refreshed every 10 s
        writeMeta(SystemClock.elapsedRealtimeNanos(), null);
        flushThread = new HandlerThread("flush");
        flushThread.start();
        flushH = new Handler(flushThread.getLooper());
        flushH.postDelayed(flusher, 1000);
    }

    private final Runnable flusher = new Runnable() {
        @Override
        public void run() {
            ticks++;
            Csv.flushAll(ticks % 5 == 0);
            if (ticks % 10 == 0) writeMeta(SystemClock.elapsedRealtimeNanos(), null);
            flushH.postDelayed(this, 1000);
        }
    };

    /** meta.json via a temp file + rename, so a reader never sees half of it.
     *  why == null: the recording is still running. returns the error or null. */
    private String writeMeta(long nowNs, String why) {
        File tmp = new File(dir, ".meta.json.tmp");
        try {
            JSONObject meta = meta(nowNs, why);
            try (Writer w = new OutputStreamWriter(new FileOutputStream(tmp), StandardCharsets.UTF_8)) {
                w.write(meta.toString(2));
            }
            if (!tmp.renameTo(new File(dir, "meta.json"))) throw new IOException("cannot rename " + tmp);
            return null;
        } catch (JSONException | IOException | RuntimeException e) {
            Log.w(TAG, "meta.json: " + e);
            return e.toString();
        }
    }

    String status() {
        double s = (SystemClock.elapsedRealtimeNanos() - t0) / 1e9;
        StringBuilder b = new StringBuilder();
        b.append(String.format(Locale.US, "%.0f s", s));
        for (ImuRecorder i : new ImuRecorder[]{accel, gyro}) {
            if (i == null) continue;
            b.append(String.format(Locale.US, "  %s %d (%.0f Hz)", i.key, i.count, i.meanRate()));
            if (i.error != null) b.append(" ").append(i.error);
        }
        if (cam != null) {
            b.append(String.format(Locale.US, "  cam_%s %d fr %.1f fps %.1f MB", cam.choice.role, cam.count,
                    cam.meanFps(), new File(cam.dir, "video.mp4").length() / 1e6));
            if (o.focus.equals("once")) b.append(cam.locked != null ? "  af locked" : "  af scanning");
            if (!Float.isNaN(cam.focusD)) b.append(String.format(Locale.US, " %.2f D", cam.focusD));
            if (cam.failed != null) b.append("  CAMERA FAILED: ").append(cam.failed);
        } else if (camError != null) {
            b.append("  CAMERA FAILED: ").append(camError);
        }
        if (gps != null) {
            if (gps.error != null) b.append("  gps: ").append(gps.error);
            else {
                b.append(String.format(Locale.US, "  gps %d fix sats %d/%d nmea %d", gps.fixes, gps.used, gps.visible,
                        gps.sentences));
                if (!Float.isNaN(gps.lastAcc)) b.append(String.format(Locale.US, " ±%.0f m", gps.lastAcc));
            }
        }
        return b.toString();
    }

    void heartbeat() {
        writeStatus(root, "recording " + dir, status());
    }

    /** blocks up to ~3 s (encoder end of stream); returns a short result line. */
    String stop(String why) {
        long stopNs = SystemClock.elapsedRealtimeNanos();
        if (flushThread != null) {
            // let a running flush / meta refresh finish, so it can't race the final meta.json
            flushH.removeCallbacks(flusher);
            flushThread.quitSafely();
            try {
                flushThread.join(3000);
            } catch (InterruptedException ignored) {
            }
        }
        if (cam != null) cam.stop();
        accel.stop();
        gyro.stop();
        if (gps != null) gps.stop();
        if (imuThread != null) imuThread.quitSafely();
        if (gpsThread != null) gpsThread.quitSafely();
        String err = writeMeta(stopNs, why);
        String result = err == null
                ? String.format(Locale.US, "done: %.1f s in %s\n%s", (stopNs - t0) / 1e9, dir, status())
                : "done, but meta.json failed: " + err;
        writeStatus(root, "done " + dir, status());
        Log.i(TAG, result);
        return result;
    }

    private JSONObject meta(long stopNs, String why) throws JSONException {
        JSONObject m = new JSONObject();
        m.put("name", o.name);
        m.put("recorder", "fp6-record android " + VERSION);
        m.put("device", Build.MANUFACTURER + " " + Build.MODEL + " (" + Build.DEVICE + "), android "
                + Build.VERSION.RELEASE + " sdk " + Build.VERSION.SDK_INT + ", " + Build.DISPLAY);
        m.put("clock", "CLOCK_BOOTTIME ns (SystemClock.elapsedRealtimeNanos) for every t_ns column");
        JSONObject a = new JSONObject();
        a.put("boottime_ns", t0);
        a.put("monotonic_ns", mono0);
        a.put("realtime_ns", wall0 * 1_000_000L);
        a.put(why != null ? "stop_boottime_ns" : "updated_boottime_ns", stopNs);
        m.put("clock_anchor", a);
        m.put("complete", why != null);
        m.put("stopped_by", why != null ? why : "nobody yet: still recording, or the app died after "
                + String.format(Locale.US, "%.0f s", (stopNs - t0) / 1e9) + " (the csv files show how far it got)");
        m.put("options", o.json());
        JSONObject cr = new JSONObject();
        cr.put("size", o.width + "x" + o.height);
        cr.put("fps", o.fps);
        cr.put("codec", "h264");
        cr.put("bitrate_mbps", o.bitrateMbps);
        cr.put("focus", o.focus);
        cr.put("cam", o.cam);
        m.put("camera_request", cr);
        m.put("imu_axes", "android sensor frame: x right, y up, z out of the screen (natural portrait "
                + "orientation) - the same axes as the raw SSC stream on nixos");
        JSONObject imu = new JSONObject();
        imu.put("accel", accel.summary());
        imu.put("gyro", gyro.summary());
        m.put("imu", imu);
        JSONArray cs = new JSONArray();
        if (cam != null) cs.put(cam.summary());
        m.put("cameras", cs);
        if (camError != null) m.put("camera_error", camError);
        m.put("gps", gps != null ? gps.summary() : JSONObject.NULL);
        return m;
    }
}
