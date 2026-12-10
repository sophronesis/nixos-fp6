package dev.sph.fp6record;

import android.Manifest;
import android.content.Context;
import android.content.pm.PackageManager;
import android.location.GnssStatus;
import android.location.Location;
import android.location.LocationListener;
import android.location.LocationManager;
import android.location.OnNmeaMessageListener;
import android.os.Handler;
import android.os.SystemClock;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.IOException;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.TimeZone;
import java.util.concurrent.Executor;

/** the GPS provider -> gps/fix.csv (one row per fix), gps/nmea.log ("t_ns
 *  sentence"), gps/status.csv (satellites per GnssStatus update). */
final class GpsRecorder implements LocationListener, OnNmeaMessageListener {
    private final LocationManager lm;
    private Csv fix, nmea, sats;
    private GnssStatus.Callback cb;
    private File dir;
    private final StringBuilder sb = new StringBuilder(192);
    private final SimpleDateFormat hms = new SimpleDateFormat("HHmmss.SSS", Locale.US);
    volatile int fixes, sentences, visible, used;
    volatile float lastAcc = Float.NaN;
    long t0, firstFixNs = -1;
    volatile int ttffMs = -1;
    String error;

    GpsRecorder(LocationManager lm) {
        this.lm = lm;
        hms.setTimeZone(TimeZone.getTimeZone("UTC"));
    }

    void start(Context ctx, File dir, Handler h) {
        this.dir = dir;
        t0 = SystemClock.elapsedRealtimeNanos();
        if (ctx.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
            error = "no location permission";
            return;
        }
        if (lm == null || !lm.isProviderEnabled(LocationManager.GPS_PROVIDER)) {
            error = "location is switched off in the settings";
            return;
        }
        try {
            if (!dir.mkdirs() && !dir.isDirectory()) throw new IOException("cannot create " + dir);
            fix = new Csv(new File(dir, "fix.csv"),
                    "t_ns,utc_time,lat,lon,alt_m,h_acc_m,v_acc_m,speed_mps,bearing_deg,utc_ms,rx_ns");
            nmea = new Csv(new File(dir, "nmea.log"), "# t_ns sentence  (t_ns = arrival, CLOCK_BOOTTIME)");
            sats = new Csv(new File(dir, "status.csv"), "t_ns,visible,used,mean_cn0_used_dbhz");
        } catch (IOException e) {
            error = e.toString();
            closeAll();
            return;
        }
        Executor ex = h::post;
        cb = new GnssStatus.Callback() {
            @Override
            public void onFirstFix(int ttff) {
                ttffMs = ttff;
            }

            @Override
            public void onSatelliteStatusChanged(GnssStatus s) {
                int n = s.getSatelliteCount(), u = 0;
                double cn0 = 0;
                for (int i = 0; i < n; i++) {
                    if (s.usedInFix(i)) {
                        u++;
                        cn0 += s.getCn0DbHz(i);
                    }
                }
                visible = n;
                used = u;
                sats.line(SystemClock.elapsedRealtimeNanos() + "," + n + "," + u + ","
                        + (u > 0 ? Csv.round(cn0 / u, 1) : ""));
            }
        };
        try {
            lm.requestLocationUpdates(LocationManager.GPS_PROVIDER, 0L, 0f, this, h.getLooper());
            lm.addNmeaListener(ex, this);
            lm.registerGnssStatusCallback(ex, cb);
        } catch (SecurityException | IllegalArgumentException e) {
            error = e.toString();
        }
    }

    @Override
    public void onLocationChanged(Location l) {
        long rx = SystemClock.elapsedRealtimeNanos();
        long t = l.getElapsedRealtimeNanos();
        sb.setLength(0);
        sb.append(t).append(',').append(hms.format(new Date(l.getTime()))).append(',')
                .append(l.getLatitude()).append(',').append(l.getLongitude()).append(',');
        if (l.hasAltitude()) sb.append(l.getAltitude());
        sb.append(',');
        if (l.hasAccuracy()) sb.append(l.getAccuracy());
        sb.append(',');
        if (l.hasVerticalAccuracy()) sb.append(l.getVerticalAccuracyMeters());
        sb.append(',');
        if (l.hasSpeed()) sb.append(l.getSpeed());
        sb.append(',');
        if (l.hasBearing()) sb.append(l.getBearing());
        sb.append(',').append(l.getTime()).append(',').append(rx);
        fix.line(sb);
        lastAcc = l.hasAccuracy() ? l.getAccuracy() : Float.NaN;
        if (firstFixNs < 0) firstFixNs = rx;
        fixes++;
    }

    @Override
    public void onNmeaMessage(String message, long timestamp) {
        nmea.line(SystemClock.elapsedRealtimeNanos() + " " + message.trim());
        sentences++;
    }

    // older platforms call these; the defaults only exist from API 30 on
    @Override
    public void onProviderEnabled(String provider) {
    }

    @Override
    public void onProviderDisabled(String provider) {
    }

    private void closeAll() {
        Csv.closeQuietly(fix);
        Csv.closeQuietly(nmea);
        Csv.closeQuietly(sats);
    }

    void stop() {
        if (lm != null && error == null) {
            lm.removeUpdates(this);
            lm.removeNmeaListener(this);
            if (cb != null) lm.unregisterGnssStatusCallback(cb);
        }
        closeAll();
        if (error != null && dir != null) { // don't leave an empty gps dir behind
            for (String f : new String[]{"fix.csv", "nmea.log", "status.csv"}) {
                //noinspection ResultOfMethodCallIgnored
                new File(dir, f).delete();
            }
            //noinspection ResultOfMethodCallIgnored
            dir.delete();
        }
    }

    JSONObject summary() throws JSONException {
        JSONObject j = new JSONObject();
        j.put("source", "LocationManager GPS_PROVIDER + NMEA listener + GnssStatus");
        if (error != null) j.put("error", error);
        j.put("fixes", fixes);
        j.put("nmea_sentences", sentences);
        j.put("first_fix_after_s", firstFixNs > 0 ? Csv.round((firstFixNs - t0) / 1e9, 1) : null);
        j.put("ttff_ms_reported", ttffMs >= 0 ? ttffMs : null);
        j.put("timestamps", "fix.csv t_ns = Location.getElapsedRealtimeNanos (the fix time), rx_ns = arrival; "
                + "nmea/status t_ns = arrival; all CLOCK_BOOTTIME ns. utc_time = the fix's UTC, HHMMSS.sss");
        return j;
    }
}
