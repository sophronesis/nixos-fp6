package dev.sph.fp6record;

import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorEventListener;
import android.hardware.SensorManager;
import android.os.Handler;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.IOException;

/** one sensor -> imu/KEY.csv t_ns,x,y,z. t_ns is SensorEvent.timestamp: the
 *  sample time the sensor hub stamped (CLOCK_BOOTTIME), not the arrival. */
final class ImuRecorder implements SensorEventListener {
    final String key;
    final Sensor sensor;
    final boolean uncalibrated;
    final int rateHz;
    private final SensorManager sm;
    private Csv csv, bias;
    private final StringBuilder sb = new StringBuilder(96);
    private float bx = Float.NaN, by = Float.NaN, bz = Float.NaN;
    private int accuracy = -1;
    volatile long count;
    long first = -1, last = -1;
    String error;

    private ImuRecorder(SensorManager sm, String key, Sensor sensor, boolean uncalibrated, int rateHz) {
        this.sm = sm;
        this.key = key;
        this.sensor = sensor;
        this.uncalibrated = uncalibrated;
        this.rateHz = rateHz;
    }

    /** raw: prefer the *_UNCALIBRATED sensor (no bias removal, like the SSC
     *  stream on nixos); its bias estimate goes to KEY_bias.csv on change. */
    static ImuRecorder create(SensorManager sm, String key, int calType, int uncalType, boolean raw, int rateHz) {
        Sensor s = raw ? sm.getDefaultSensor(uncalType) : null;
        boolean uncal = s != null;
        if (s == null) s = sm.getDefaultSensor(calType);
        return new ImuRecorder(sm, key, s, uncal, rateHz);
    }

    void start(File dir, Handler h) {
        if (sensor == null) {
            error = "no " + key + " sensor";
            return;
        }
        try {
            csv = new Csv(new File(dir, key + ".csv"), "t_ns,x,y,z");
            if (uncalibrated) bias = new Csv(new File(dir, key + "_bias.csv"), "t_ns,bx,by,bz");
        } catch (IOException e) {
            error = e.toString();
            return;
        }
        int periodUs = Math.max(1_000_000 / rateHz, sensor.getMinDelay());
        // maxReportLatency 0: no hub batching, each sample comes on its own
        if (!sm.registerListener(this, sensor, periodUs, 0, h)) error = "registerListener refused";
    }

    @Override
    public void onSensorChanged(SensorEvent e) {
        long t = e.timestamp;
        float[] v = e.values;
        sb.setLength(0);
        sb.append(t).append(',').append(v[0]).append(',').append(v[1]).append(',').append(v[2]);
        csv.line(sb);
        if (bias != null && v.length >= 6 && (v[3] != bx || v[4] != by || v[5] != bz)) {
            bx = v[3];
            by = v[4];
            bz = v[5];
            sb.setLength(0);
            sb.append(t).append(',').append(bx).append(',').append(by).append(',').append(bz);
            bias.line(sb);
        }
        if (first < 0) first = t;
        last = t;
        count++;
    }

    @Override
    public void onAccuracyChanged(Sensor s, int acc) {
        accuracy = acc;
    }

    double meanRate() {
        return count > 1 && last > first ? (count - 1) / ((last - first) / 1e9) : 0;
    }

    void stop() {
        if (sensor != null) sm.unregisterListener(this);
        Csv.closeQuietly(csv);
        Csv.closeQuietly(bias);
    }

    JSONObject summary() throws JSONException {
        JSONObject j = new JSONObject();
        j.put("file", "imu/" + key + ".csv");
        if (error != null) j.put("error", error);
        if (sensor != null) {
            j.put("sensor", sensor.getName());
            j.put("vendor", sensor.getVendor());
            j.put("type", sensor.getStringType());
            j.put("uncalibrated", uncalibrated);
            if (uncalibrated) j.put("bias_file", "imu/" + key + "_bias.csv (android's bias estimate, a row per change)");
            j.put("requested_rate_hz", rateHz);
            j.put("max_rate_hz", sensor.getMinDelay() > 0 ? 1e6 / sensor.getMinDelay() : null);
            j.put("resolution", (double) sensor.getResolution());
            j.put("max_range", (double) sensor.getMaximumRange());
            j.put("fifo_max_events", sensor.getFifoMaxEventCount());
            j.put("last_accuracy", accuracy);
        }
        j.put("samples", count);
        j.put("mean_rate_hz", count > 1 ? Csv.round(meanRate(), 2) : null);
        j.put("units", key.equals("accel") ? "m/s^2" : "rad/s");
        j.put("timestamps", "SensorEvent.timestamp (sensor hub sample time), CLOCK_BOOTTIME ns");
        if (csv != null && csv.error != null) j.put("write_error", csv.error.toString());
        return j;
    }
}
