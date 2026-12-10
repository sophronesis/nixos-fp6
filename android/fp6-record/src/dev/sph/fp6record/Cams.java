package dev.sph.fp6record;

import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraManager;
import android.util.Log;
import android.util.SizeF;

import java.util.ArrayList;
import java.util.List;

/** the cameras android lets an app open, with a role each: main (first back
 *  camera), wide (a back camera with a much wider view), tele, front. */
final class Cams {
    static final class Choice {
        String id, role;
        int facing;
        float focalMm, fovDeg;
        boolean af;

        String label() {
            return role + "  id " + id + "  " + Math.round(fovDeg) + "°" + (af ? "" : "  fixed focus");
        }
    }

    static List<Choice> list(CameraManager cm) {
        List<Choice> out = new ArrayList<>();
        try {
            for (String id : cm.getCameraIdList()) {
                CameraCharacteristics c = cm.getCameraCharacteristics(id);
                Choice x = new Choice();
                x.id = id;
                Integer f = c.get(CameraCharacteristics.LENS_FACING);
                x.facing = f == null ? -1 : f;
                float[] fl = c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS);
                x.focalMm = fl != null && fl.length > 0 ? fl[0] : 0;
                SizeF ps = c.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE);
                x.fovDeg = ps != null && x.focalMm > 0
                        ? (float) Math.toDegrees(2 * Math.atan(ps.getWidth() / (2 * x.focalMm))) : 0;
                Float mf = c.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE);
                x.af = mf != null && mf > 0;
                out.add(x);
            }
        } catch (CameraAccessException | RuntimeException e) {
            Log.e("fp6-record", "camera list", e);
        }
        Choice main = null, front = null, wide = null;
        for (Choice x : out) {
            if (x.facing == CameraCharacteristics.LENS_FACING_BACK && main == null) main = x;
            if (x.facing == CameraCharacteristics.LENS_FACING_FRONT && front == null) front = x;
        }
        for (Choice x : out) {
            if (main != null && x != main && x.facing == CameraCharacteristics.LENS_FACING_BACK
                    && x.fovDeg > main.fovDeg * 1.25f && (wide == null || x.fovDeg > wide.fovDeg)) wide = x;
        }
        for (Choice x : out) {
            if (x == main) x.role = "main";
            else if (x == front) x.role = "front";
            else if (x == wide) x.role = "wide";
            else if (main != null && x.facing == CameraCharacteristics.LENS_FACING_BACK
                    && x.fovDeg > 0 && x.fovDeg < main.fovDeg / 1.4f) x.role = "tele" + x.id;
            else x.role = "cam" + x.id;
        }
        return out;
    }

    static Choice find(List<Choice> l, String want) {
        for (Choice x : l) if (x.role.equals(want)) return x;
        for (Choice x : l) if (x.id.equals(want)) return x;
        return null;
    }

    static String names(List<Choice> l) {
        StringBuilder sb = new StringBuilder();
        for (Choice x : l) sb.append(sb.length() > 0 ? ", " : "").append(x.role).append(" (id ").append(x.id).append(')');
        return sb.toString();
    }
}
