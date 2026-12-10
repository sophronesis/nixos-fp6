package dev.sph.fp6record;

import android.content.SharedPreferences;
import android.os.Bundle;

import org.json.JSONException;
import org.json.JSONObject;

/** recording settings: from the form, from `am start --es KEY VALUE` extras, kept in prefs. */
final class Opts {
    static final String[] KEYS = {"name", "cam", "size", "fps", "focus", "imu_rate", "imu", "bitrate",
            "gps", "exposure_us", "iso", "delay"};

    String name = "rec";
    String cam = "main";
    int width = 1920, height = 1080;
    int fps = 30;
    String focus = "once";      // once | auto | dioptres (0 = infinity)
    int imuRate = 500;
    String imu = "raw";         // raw = *_UNCALIBRATED sensors, cal = android's bias-corrected ones
    int bitrateMbps = 16;
    boolean gps = true;
    long exposureUs = 0;        // 0 = auto exposure
    int iso = 0;                // with exposure_us; 0 = 400
    int delayS = 0;

    String get(String k) {
        switch (k) {
            case "name": return name;
            case "cam": return cam;
            case "size": return width + "x" + height;
            case "fps": return Integer.toString(fps);
            case "focus": return focus;
            case "imu_rate": return Integer.toString(imuRate);
            case "imu": return imu;
            case "bitrate": return Integer.toString(bitrateMbps);
            case "gps": return gps ? "1" : "0";
            case "exposure_us": return Long.toString(exposureUs);
            case "iso": return Integer.toString(iso);
            case "delay": return Integer.toString(delayS);
            default: throw new IllegalArgumentException("unknown option " + k);
        }
    }

    /** @throws IllegalArgumentException with a message fit for the status line */
    void set(String k, String v) {
        v = v.trim();
        try {
            switch (k) {
                case "name":
                    if (!v.matches("[A-Za-z0-9_.-]+"))
                        throw new IllegalArgumentException("name: letters, digits, _ - . only");
                    name = v;
                    break;
                case "cam":
                    if (v.isEmpty()) throw new IllegalArgumentException("cam: empty");
                    cam = v;
                    break;
                case "size": {
                    String[] p = v.toLowerCase().split("x");
                    if (p.length != 2) throw new IllegalArgumentException("size: WxH, e.g. 1920x1080");
                    int w = Integer.parseInt(p[0]), h = Integer.parseInt(p[1]);
                    if (w < 16 || h < 16 || w > 8192 || h > 8192) throw new IllegalArgumentException("size: out of range");
                    width = w;
                    height = h;
                    break;
                }
                case "fps": fps = range(k, Integer.parseInt(v), 1, 240); break;
                case "focus":
                    if (!v.equals("once") && !v.equals("auto")) {
                        float d = Float.parseFloat(v);
                        if (!(d >= 0 && d <= 50))
                            throw new IllegalArgumentException("focus: once, auto or dioptres 0-50 (0 = infinity)");
                    }
                    focus = v;
                    break;
                case "imu_rate": imuRate = range(k, Integer.parseInt(v), 1, 2000); break;
                case "imu":
                    if (!v.equals("raw") && !v.equals("cal")) throw new IllegalArgumentException("imu: raw or cal");
                    imu = v;
                    break;
                case "bitrate": bitrateMbps = range(k, Integer.parseInt(v), 1, 200); break;
                case "gps": gps = v.equals("1") || v.equalsIgnoreCase("true") || v.equalsIgnoreCase("on"); break;
                case "exposure_us":
                    long e = Long.parseLong(v);
                    if (e < 0 || e > 1_000_000) throw new IllegalArgumentException("exposure_us: 0 (auto) to 1000000");
                    exposureUs = e;
                    break;
                case "iso": iso = range(k, Integer.parseInt(v), 0, 100000); break;
                case "delay": delayS = range(k, Integer.parseInt(v), 0, 600); break;
                default: throw new IllegalArgumentException("unknown option " + k);
            }
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException(k + ": not a number: " + v);
        }
    }

    private static int range(String k, int v, int lo, int hi) {
        if (v < lo || v > hi) throw new IllegalArgumentException(k + ": " + lo + "-" + hi);
        return v;
    }

    @SuppressWarnings("deprecation")
    void fromExtras(Bundle b) {
        if (b == null) return;
        for (String k : KEYS) if (b.containsKey(k)) set(k, String.valueOf(b.get(k)));
    }

    void load(SharedPreferences p) {
        for (String k : KEYS) {
            String v = p.getString(k, null);
            if (v == null) continue;
            try {
                set(k, v);
            } catch (IllegalArgumentException ignored) {
                // a stale or broken value keeps the default
            }
        }
    }

    void save(SharedPreferences p) {
        SharedPreferences.Editor e = p.edit();
        for (String k : KEYS) e.putString(k, get(k));
        e.apply();
    }

    JSONObject json() throws JSONException {
        JSONObject j = new JSONObject();
        for (String k : KEYS) j.put(k, get(k));
        return j;
    }
}
