package dev.sph.fp6record;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Typeface;
import android.hardware.camera2.CameraManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.InputType;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.Spinner;
import android.widget.TextView;
import android.view.TextureView;

import java.util.ArrayList;
import java.util.List;

/** the form + preview + status. scripts drive it with
 *    am start -n dev.sph.fp6record/.MainActivity -a dev.sph.fp6record.START --es name NAME [--es KEY VALUE ...]
 *    am start -n dev.sph.fp6record/.MainActivity -a dev.sph.fp6record.STOP
 *  and watch Documents/fp6-record/status.txt. leaving the app stops the
 *  recording cleanly (android takes the camera and sensors from background apps). */
public final class MainActivity extends Activity {
    static final String TAG = "fp6-record";
    static final String ACT_START = "dev.sph.fp6record.START";
    static final String ACT_STOP = "dev.sph.fp6record.STOP";
    private static final String[] PERMS = {Manifest.permission.CAMERA,
            Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION};
    private static final String[] SIZES = {"1920x1080", "1280x720", "3840x2160", "1280x960", "640x480"};
    private static final String[] FPS = {"30", "60", "24", "15"};

    private final Handler ui = new Handler(Looper.getMainLooper());
    private final Opts opts = new Opts();
    private SharedPreferences prefs;
    private List<Cams.Choice> cams;

    private FrameLayout previewBox;
    private TextureView preview;
    private TextView status;
    private EditText name, focus, imuRate, bitrate;
    private Spinner cam, size, fps;
    private CheckBox gps;
    private Button button;
    private final List<View> form = new ArrayList<>();

    private Recorder rec;
    private boolean stopping, pending, startWhenPermitted;
    private int countdown, previewWaits;

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        prefs = getSharedPreferences("opts", MODE_PRIVATE);
        opts.load(prefs);
        cams = Cams.list((CameraManager) getSystemService(CAMERA_SERVICE));
        setContentView(buildUi());
        fillForm();
        show("ready. datasets go to " + Recorder.root(this) + "\ncameras: " + Cams.names(cams));
        // a recreated activity must not replay an old START
        if (saved == null) handle(getIntent());
        if (!permitted()) requestPermissions(PERMS, 1);
    }

    @Override
    protected void onNewIntent(Intent i) {
        super.onNewIntent(i);
        handle(i);
    }

    private void handle(Intent i) {
        if (i == null || i.getAction() == null) return;
        if (ACT_STOP.equals(i.getAction())) {
            stop("stop intent");
        } else if (ACT_START.equals(i.getAction())) {
            if (rec != null || pending) {
                show("already recording, START ignored");
                return;
            }
            try {
                opts.fromExtras(i.getExtras());
            } catch (IllegalArgumentException e) {
                show("bad START extras: " + e.getMessage());
                Recorder.writeStatus(Recorder.root(this), "error " + e.getMessage(), null);
                return;
            }
            fillForm();
            // started over adb with the screen locked: show up anyway
            setShowWhenLocked(true);
            setTurnScreenOn(true);
            start(true);
        }
    }

    private boolean permitted() {
        return checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED;
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] perms, int[] results) {
        if (startWhenPermitted) {
            startWhenPermitted = false;
            start(true); // whatever was granted: streams without permission report it in meta.json
        }
    }

    @Override
    protected void onStop() {
        super.onStop();
        if (pending) cancelCountdown();
        if (rec != null) stop("the app left the foreground");
    }

    // ---- ui ---------------------------------------------------------------

    private int dp(float v) {
        return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics()));
    }

    private TextView label(String s) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setPadding(dp(4), 0, dp(4), 0);
        return t;
    }

    private EditText field(String hint, int type, float ems) {
        EditText e = new EditText(this);
        e.setHint(hint);
        e.setInputType(type);
        e.setSingleLine(true);
        e.setMinEms((int) ems);
        form.add(e);
        return e;
    }

    private Spinner spinner(List<String> items) {
        Spinner s = new Spinner(this);
        ArrayAdapter<String> a = new ArrayAdapter<>(this, android.R.layout.simple_spinner_item, items);
        a.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        s.setAdapter(a);
        form.add(s);
        return s;
    }

    private LinearLayout row(View... vs) {
        LinearLayout r = new LinearLayout(this);
        r.setOrientation(LinearLayout.HORIZONTAL);
        r.setGravity(Gravity.CENTER_VERTICAL);
        for (View v : vs) r.addView(v);
        return r;
    }

    private View buildUi() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setFitsSystemWindows(true);
        root.setBackgroundColor(Color.rgb(16, 16, 16));
        root.setPadding(dp(8), dp(8), dp(8), dp(8));

        previewBox = new FrameLayout(this);
        previewBox.setBackgroundColor(Color.BLACK);
        preview = new TextureView(this);
        previewBox.addView(preview, new FrameLayout.LayoutParams(0, 0, Gravity.CENTER));
        previewBox.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            if (r - l != or - ol || b - t != ob - ot) ui.post(this::fitPreview);
        });
        root.addView(previewBox, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));

        status = new TextView(this);
        status.setTypeface(Typeface.MONOSPACE);
        status.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        status.setPadding(0, dp(6), 0, dp(6));
        root.addView(status);

        name = field("name", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS, 6);
        button = new Button(this);
        button.setText("start");
        button.setOnClickListener(v -> onButton());
        LinearLayout r1 = row(label("name"), name, button);
        ((LinearLayout.LayoutParams) name.getLayoutParams()).weight = 1;
        name.getLayoutParams().width = 0;
        root.addView(r1);

        List<String> camLabels = new ArrayList<>();
        for (Cams.Choice c : cams) camLabels.add(c.label());
        cam = spinner(camLabels);
        root.addView(row(label("camera"), cam));
        size = spinner(list(SIZES));
        fps = spinner(list(FPS));
        root.addView(row(label("size"), size, label("fps"), fps));

        focus = field("once|auto|D", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS, 4);
        imuRate = field("Hz", InputType.TYPE_CLASS_NUMBER, 3);
        root.addView(row(label("focus"), focus, label("imu Hz"), imuRate));
        bitrate = field("Mbit/s", InputType.TYPE_CLASS_NUMBER, 3);
        gps = new CheckBox(this);
        gps.setText("gps");
        form.add(gps);
        root.addView(row(label("Mbit/s"), bitrate, gps));
        return root;
    }

    private static List<String> list(String[] a) {
        List<String> l = new ArrayList<>();
        for (String s : a) l.add(s);
        return l;
    }

    private static void select(Spinner s, String v) {
        @SuppressWarnings("unchecked")
        ArrayAdapter<String> a = (ArrayAdapter<String>) s.getAdapter();
        int i = a.getPosition(v);
        if (i < 0) {
            a.add(v);
            i = a.getPosition(v);
        }
        s.setSelection(i);
    }

    private void fillForm() {
        name.setText(opts.name);
        Cams.Choice c = Cams.find(cams, opts.cam);
        if (c != null) cam.setSelection(cams.indexOf(c));
        select(size, opts.get("size"));
        select(fps, opts.get("fps"));
        focus.setText(opts.focus);
        imuRate.setText(opts.get("imu_rate"));
        bitrate.setText(opts.get("bitrate"));
        gps.setChecked(opts.gps);
        fitPreview();
    }

    private void readForm() {
        opts.set("name", name.getText().toString());
        if (cam.getSelectedItemPosition() >= 0 && cam.getSelectedItemPosition() < cams.size())
            opts.set("cam", cams.get(cam.getSelectedItemPosition()).role);
        opts.set("size", String.valueOf(size.getSelectedItem()));
        opts.set("fps", String.valueOf(fps.getSelectedItem()));
        opts.set("focus", focus.getText().toString());
        opts.set("imu_rate", imuRate.getText().toString());
        opts.set("bitrate", bitrate.getText().toString());
        opts.set("gps", gps.isChecked() ? "1" : "0");
    }

    /** the preview shows the video's frame upright in portrait: aspect h:w. */
    private void fitPreview() {
        int bw = previewBox.getWidth(), bh = previewBox.getHeight();
        if (bw == 0 || bh == 0) return;
        double aspect = (double) opts.height / opts.width; // view width / view height
        int w = bw, h = (int) (bw / aspect);
        if (h > bh) {
            h = bh;
            w = (int) (bh * aspect);
        }
        FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) preview.getLayoutParams();
        if (lp.width != w || lp.height != h) {
            lp.width = w;
            lp.height = h;
            preview.setLayoutParams(lp);
        }
    }

    private void setFormEnabled(boolean on) {
        for (View v : form) v.setEnabled(on);
    }

    private void show(String s) {
        status.setText(s);
    }

    // ---- start / stop -----------------------------------------------------

    private void onButton() {
        if (rec != null || pending) stop("button");
        else start(false);
    }

    private void start(boolean fromIntent) {
        if (rec != null || pending || stopping) return;
        if (!fromIntent) {
            try {
                readForm();
            } catch (IllegalArgumentException e) {
                show(e.getMessage());
                return;
            }
        }
        if (!permitted()) {
            startWhenPermitted = true;
            requestPermissions(PERMS, 1);
            return;
        }
        opts.save(prefs);
        fitPreview();
        setFormEnabled(false);
        button.setText("stop");
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        pending = true;
        countdown = opts.delayS;
        previewWaits = 0;
        tick();
    }

    private void tick() {
        if (!pending) return;
        if (countdown > 0) {
            show("starting in " + countdown + " ...");
            countdown--;
            ui.postDelayed(this::tick, 1000);
            return;
        }
        // an adb START can beat the first layout: give the preview ~1 s
        if (preview.getSurfaceTexture() == null && previewWaits++ < 10) {
            ui.postDelayed(this::tick, 100);
            return;
        }
        pending = false;
        rec = new Recorder(this, opts, cams);
        try {
            rec.start(preview.getSurfaceTexture());
        } catch (Exception e) {
            Log.e(TAG, "start", e);
            String msg = "start failed: " + e.getMessage();
            Recorder.writeStatus(rec.root, "error " + msg, null);
            rec = null;
            idle(msg);
            return;
        }
        ui.post(statusLoop);
    }

    private int beats;
    private final Runnable statusLoop = new Runnable() {
        @Override
        public void run() {
            Recorder r = rec;
            if (r == null || stopping) return;
            show("REC " + r.dir.getName() + "\n" + r.status().replace("  ", "\n"));
            if (beats++ % 4 == 0) r.heartbeat();
            ui.postDelayed(this, 500);
        }
    };

    private void cancelCountdown() {
        pending = false;
        idle("cancelled");
    }

    private void stop(final String why) {
        if (pending) {
            cancelCountdown();
            return;
        }
        if (rec == null || stopping) return;
        stopping = true;
        button.setEnabled(false);
        button.setText("stopping");
        show("stopping (" + why + ") ...");
        final Recorder r = rec;
        new Thread(() -> {
            final String res = r.stop(why);
            ui.post(() -> {
                rec = null;
                stopping = false;
                idle(res.replace("  ", "\n"));
            });
        }, "stop").start();
    }

    private void idle(String msg) {
        setFormEnabled(true);
        button.setEnabled(true);
        button.setText("start");
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        setShowWhenLocked(false);
        setTurnScreenOn(false);
        show(msg);
    }
}
