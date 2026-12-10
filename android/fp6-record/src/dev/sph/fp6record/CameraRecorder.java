package dev.sph.fp6record;

import android.graphics.Rect;
import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CameraMetadata;
import android.hardware.camera2.CaptureFailure;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.CaptureResult;
import android.hardware.camera2.TotalCaptureResult;
import android.hardware.camera2.params.OutputConfiguration;
import android.hardware.camera2.params.SessionConfiguration;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.media.MediaMuxer;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.util.Log;
import android.util.Range;
import android.util.Size;
import android.util.SizeF;
import android.view.Surface;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executor;
import java.util.concurrent.TimeUnit;

/** camera2 -> MediaCodec h264 (hardware) -> cam_ROLE/video.mp4, with
 *    video.h264 the same stream as raw annex-b, written unbuffered: it stays
 *               playable when the app dies (the mp4 needs a clean stop for
 *               its index). deleted after a clean mp4 stop
 *    data.csv   frame,t_ns,pts_ns   row k = video frame k (no B-frames)
 *    frames.csv per capture result: exposure, frame duration, rolling
 *               shutter skew, iso, focus distance, af/lens state
 *  t_ns is SENSOR_TIMESTAMP (start of exposure of the first row). the
 *  encoder output carries the same instant in microseconds because the
 *  encoder stream asks for TIMESTAMP_BASE_SENSOR (API 33+); without it a
 *  video stream gets CLOCK_MONOTONIC stamps instead. */
final class CameraRecorder {
    private static final String TAG = "fp6-record";
    final Cams.Choice choice;
    final File dir;
    private final Opts o;
    private final CameraManager cm;
    final CameraCharacteristics ch;
    private final boolean hasAf, manualFocus, manualSensor;

    private HandlerThread camThread, encThread;
    private Handler camH, encH;
    private volatile CameraDevice dev;
    private volatile CameraCaptureSession session;
    private MediaCodec enc;
    private Surface encSurface, preview;
    private MediaMuxer mux;
    private FileOutputStream raw;
    private FileChannel rawCh;
    private byte[] csd; // SPS + PPS, repeated before every keyframe of video.h264
    private volatile String rawState = "not started";
    private volatile int track = -1;
    private boolean encStarted;
    private volatile boolean stopping;
    private CaptureRequest.Builder rb;
    private Csv data, frames;
    private final ConcurrentHashMap<Long, Long> sensorNs = new ConcurrentHashMap<>();
    private final CountDownLatch eos = new CountDownLatch(1);
    private final StringBuilder sb = new StringBuilder(160);

    volatile long count, results, unmatched, captureFailures, bytes;
    private long firstPtsUs = -1;
    volatile long firstT = -1, lastT = -1;
    private long firstResultT = -1;
    volatile String failed;
    volatile boolean streaming;
    volatile float focusD = Float.NaN;
    volatile int afState = -1;
    private String encoderName, fpsNote, previewNote, exposureNote, focusNote, eosNote, muxError;
    private Range<Integer> fpsRange;
    private Rect crop;
    private float[] firstIntrinsics, firstDistortion;
    volatile JSONObject locked;
    private boolean lockRequested;

    CameraRecorder(CameraManager cm, Cams.Choice choice, File dir, Opts o) throws CameraAccessException {
        this.cm = cm;
        this.choice = choice;
        this.dir = dir;
        this.o = o;
        ch = cm.getCameraCharacteristics(choice.id);
        Float minFocus = ch.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE);
        int[] afModes = ch.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES);
        manualFocus = minFocus != null && minFocus > 0 && has(afModes, CameraMetadata.CONTROL_AF_MODE_OFF);
        hasAf = minFocus != null && minFocus > 0 && has(afModes, CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO);
        manualSensor = has(ch.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES),
                CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR);
    }

    private static boolean has(int[] a, int v) {
        if (a == null) return false;
        for (int x : a) if (x == v) return true;
        return false;
    }

    void start(SurfaceTexture previewTexture) {
        try {
            Size want = new Size(o.width, o.height);
            StreamConfigurationMap map = ch.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            List<Size> sizes = Arrays.asList(map.getOutputSizes(MediaCodec.class));
            if (!sizes.contains(want)) throw new IllegalArgumentException(
                    want + " not offered for video by camera " + choice.id + ", try one of " + sizes);
            if (previewTexture != null) {
                if (Arrays.asList(map.getOutputSizes(SurfaceTexture.class)).contains(want)) {
                    previewTexture.setDefaultBufferSize(o.width, o.height);
                    preview = new Surface(previewTexture);
                } else {
                    previewNote = "no preview: " + want + " not offered for a SurfaceTexture";
                }
            }
            if (!dir.mkdirs() && !dir.isDirectory()) throw new IOException("cannot create " + dir);
            data = new Csv(new File(dir, "data.csv"), "frame,t_ns,pts_ns");
            frames = new Csv(new File(dir, "frames.csv"),
                    "t_ns,frame_number,exposure_ns,frame_duration_ns,rolling_shutter_skew_ns,iso,"
                            + "focus_diopters,af_state,lens_state");
            camThread = new HandlerThread("cam");
            camThread.start();
            camH = new Handler(camThread.getLooper());
            encThread = new HandlerThread("enc");
            encThread.start();
            encH = new Handler(encThread.getLooper());
            setupEncoder();
            cm.openCamera(choice.id, devCb, camH);
        } catch (Exception e) {
            fail(e.getMessage() != null ? e.getMessage() : e.toString());
        }
    }

    private void fail(String why) {
        if (failed != null) return;
        failed = why;
        Log.e(TAG, "cam_" + choice.role + ": " + why);
    }

    // ---- encoder ----------------------------------------------------------

    private void setupEncoder() throws IOException {
        MediaFormat f = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, o.width, o.height);
        f.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
        f.setInteger(MediaFormat.KEY_BIT_RATE, o.bitrateMbps * 1_000_000);
        f.setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR);
        f.setInteger(MediaFormat.KEY_FRAME_RATE, o.fps);
        f.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);
        f.setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0);
        f.setInteger(MediaFormat.KEY_PRIORITY, 0); // realtime
        f.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh);
        MediaCodecList list = new MediaCodecList(MediaCodecList.REGULAR_CODECS);
        String name = list.findEncoderForFormat(f);
        if (name == null) {
            f.removeKey(MediaFormat.KEY_PROFILE);
            name = list.findEncoderForFormat(f);
        }
        if (name == null) throw new IOException("no h264 encoder for " + o.width + "x" + o.height + "@" + o.fps);
        encoderName = name;
        enc = MediaCodec.createByCodecName(name);
        enc.setCallback(encCb, encH);
        enc.configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
        encSurface = enc.createInputSurface();
        mux = new MediaMuxer(new File(dir, "video.mp4").getPath(), MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);
        raw = new FileOutputStream(new File(dir, "video.h264"));
        rawCh = raw.getChannel();
        Csv.track(raw);
        rawState = "recording (the crash copy: if the mp4 is unplayable, use this)";
        enc.start();
        encStarted = true;
    }

    private final MediaCodec.Callback encCb = new MediaCodec.Callback() {
        @Override
        public void onInputBufferAvailable(MediaCodec codec, int index) {
            // surface input: never called
        }

        @Override
        public void onOutputFormatChanged(MediaCodec codec, MediaFormat format) {
            track = mux.addTrack(format);
            mux.start();
        }

        @Override
        public void onOutputBufferAvailable(MediaCodec codec, int index, MediaCodec.BufferInfo info) {
            try {
                boolean config = (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0;
                ByteBuffer b = info.size > 0 ? codec.getOutputBuffer(index) : null;
                if (config && b != null) {
                    csd = new byte[info.size];
                    slice(b, info).get(csd);
                } else if (b != null && track >= 0) {
                    mux.writeSampleData(track, b, info);
                    if ((info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0 && csd != null && !startsWithSps(b, info))
                        writeRaw(ByteBuffer.wrap(csd));
                    writeRaw(slice(b, info));
                    bytes += info.size;
                    long pts = info.presentationTimeUs;
                    if (firstPtsUs < 0) firstPtsUs = pts;
                    Long t = sensorNs.remove(pts);
                    long tns;
                    if (t != null) {
                        tns = t;
                    } else {
                        tns = pts * 1000;
                        unmatched++;
                    }
                    data.line(count + "," + tns + "," + (pts - firstPtsUs) * 1000);
                    if (firstT < 0) firstT = tns;
                    lastT = tns;
                    count++;
                }
            } catch (RuntimeException e) {
                fail("muxer: " + e);
            } finally {
                codec.releaseOutputBuffer(index, false);
            }
            if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) eos.countDown();
        }

        @Override
        public void onError(MediaCodec codec, MediaCodec.CodecException e) {
            fail("encoder: " + e.getDiagnosticInfo());
            eos.countDown();
        }
    };

    private static ByteBuffer slice(ByteBuffer b, MediaCodec.BufferInfo info) {
        ByteBuffer d = b.duplicate();
        d.limit(info.offset + info.size).position(info.offset);
        return d;
    }

    /** annex-b: 2-3 zero bytes, a 1, then the NAL header (type 7 = SPS) */
    private static boolean startsWithSps(ByteBuffer b, MediaCodec.BufferInfo info) {
        int p = info.offset, end = info.offset + info.size, i = p;
        while (i < end && i < p + 3 && b.get(i) == 0) i++;
        return i - p >= 2 && i + 1 < end && b.get(i) == 1 && (b.get(i + 1) & 0x1f) == 7;
    }

    /** on the encoder thread; an error only ends the crash copy, never the mp4 */
    private void writeRaw(ByteBuffer bb) {
        FileChannel c = rawCh;
        if (c == null) return;
        try {
            while (bb.hasRemaining()) c.write(bb);
        } catch (IOException e) {
            rawState = "write failed, stopped: " + e;
            rawCh = null;
        }
    }

    // ---- camera -----------------------------------------------------------

    private final CameraDevice.StateCallback devCb = new CameraDevice.StateCallback() {
        @Override
        public void onOpened(CameraDevice d) {
            if (stopping) {
                d.close();
                return;
            }
            dev = d;
            try {
                rb = buildRequest(d);
                List<OutputConfiguration> outs = new ArrayList<>();
                OutputConfiguration eo = new OutputConfiguration(encSurface);
                if (Build.VERSION.SDK_INT >= 33) eo.setTimestampBase(OutputConfiguration.TIMESTAMP_BASE_SENSOR);
                outs.add(eo);
                if (preview != null) outs.add(new OutputConfiguration(preview));
                Executor ex = camH::post;
                SessionConfiguration sc = new SessionConfiguration(SessionConfiguration.SESSION_REGULAR, outs, ex, sessCb);
                // lets the HAL pick the sensor mode for the fps range up front
                sc.setSessionParameters(rb.build());
                d.createCaptureSession(sc);
            } catch (Exception e) {
                fail("session: " + e);
            }
        }

        @Override
        public void onDisconnected(CameraDevice d) {
            fail("camera disconnected (another app took it?)");
            d.close();
        }

        @Override
        public void onError(CameraDevice d, int error) {
            fail("camera error " + error);
            d.close();
        }
    };

    private final CameraCaptureSession.StateCallback sessCb = new CameraCaptureSession.StateCallback() {
        @Override
        public void onConfigured(CameraCaptureSession s) {
            session = s;
            if (stopping) return;
            try {
                s.setRepeatingRequest(rb.build(), capCb, camH);
                streaming = true;
                Log.i(TAG, "cam_" + choice.role + ": streaming " + o.width + "x" + o.height + " fps " + fpsRange);
            } catch (Exception e) {
                fail("repeating request: " + e);
            }
        }

        @Override
        public void onConfigureFailed(CameraCaptureSession s) {
            fail("capture session refused " + o.width + "x" + o.height + "@" + o.fps);
        }
    };

    private CaptureRequest.Builder buildRequest(CameraDevice d) throws CameraAccessException {
        CaptureRequest.Builder b = d.createCaptureRequest(CameraDevice.TEMPLATE_RECORD);
        b.addTarget(encSurface);
        if (preview != null) b.addTarget(preview);
        b.set(CaptureRequest.CONTROL_MODE, CameraMetadata.CONTROL_MODE_AUTO);
        fpsRange = pickFps();
        b.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, fpsRange);
        // VIO wants the plain sensor image: no EIS warp, no OIS lens shifts
        // (both move the principal point under the gyro's feet), no
        // distortion correction (the raw image is what LENS_DISTORTION models)
        b.set(CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE, CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_OFF);
        if (has(ch.get(CameraCharacteristics.LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION),
                CameraMetadata.LENS_OPTICAL_STABILIZATION_MODE_OFF))
            b.set(CaptureRequest.LENS_OPTICAL_STABILIZATION_MODE, CameraMetadata.LENS_OPTICAL_STABILIZATION_MODE_OFF);
        if (has(ch.get(CameraCharacteristics.DISTORTION_CORRECTION_AVAILABLE_MODES),
                CameraMetadata.DISTORTION_CORRECTION_MODE_OFF))
            b.set(CaptureRequest.DISTORTION_CORRECTION_MODE, CameraMetadata.DISTORTION_CORRECTION_MODE_OFF);
        if (o.focus.equals("once") || o.focus.equals("auto")) {
            if (hasAf) b.set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO);
            else focusNote = "camera has no autofocus";
        } else if (manualFocus) {
            b.set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_OFF);
            b.set(CaptureRequest.LENS_FOCUS_DISTANCE, Float.parseFloat(o.focus));
        } else {
            focusNote = "camera has no manual focus, focus " + o.focus + " ignored";
        }
        if (o.exposureUs > 0) {
            if (manualSensor) {
                b.set(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_OFF);
                b.set(CaptureRequest.SENSOR_EXPOSURE_TIME, o.exposureUs * 1000L);
                b.set(CaptureRequest.SENSOR_SENSITIVITY, o.iso > 0 ? o.iso : 400);
                b.set(CaptureRequest.SENSOR_FRAME_DURATION, 1_000_000_000L / o.fps);
            } else {
                exposureNote = "camera has no MANUAL_SENSOR, exposure stays auto";
            }
        }
        return b;
    }

    private Range<Integer> pickFps() {
        Range<Integer>[] rs = ch.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES);
        Range<Integer> best = null;
        for (Range<Integer> r : rs) if (r.getLower() == o.fps && r.getUpper() == o.fps) return r;
        for (Range<Integer> r : rs)
            if (r.getUpper() == o.fps && (best == null || r.getLower() > best.getLower())) best = r;
        if (best != null) {
            fpsNote = "no fixed " + o.fps + " fps range, using " + best + " (the rate may drop in the dark)";
            return best;
        }
        for (Range<Integer> r : rs)
            if (r.getLower().equals(r.getUpper()) && r.getUpper() < o.fps && (best == null || r.getUpper() > best.getUpper()))
                best = r;
        if (best == null) best = rs[rs.length - 1];
        fpsNote = o.fps + " fps not offered (ranges " + Arrays.toString(rs) + "), using " + best;
        return best;
    }

    private final CameraCaptureSession.CaptureCallback capCb = new CameraCaptureSession.CaptureCallback() {
        @Override
        public void onCaptureStarted(CameraCaptureSession s, CaptureRequest r, long ts, long frameNumber) {
            // arrives before the frame reaches the encoder: key by the
            // encoder's microsecond pts, keep the full nanoseconds
            sensorNs.put(ts / 1000, ts);
            if (sensorNs.size() > 240) {
                final long cut = ts / 1000 - 5_000_000;
                sensorNs.keySet().removeIf(k -> k < cut);
            }
        }

        @Override
        public void onCaptureCompleted(CameraCaptureSession s, CaptureRequest r, TotalCaptureResult res) {
            onResult(res);
        }

        @Override
        public void onCaptureFailed(CameraCaptureSession s, CaptureRequest r, CaptureFailure f) {
            captureFailures++;
        }
    };

    private void num(Object v) {
        if (v != null) sb.append(v);
    }

    private void onResult(TotalCaptureResult r) {
        Long tObj = r.get(CaptureResult.SENSOR_TIMESTAMP);
        if (tObj == null) return;
        long t = tObj;
        results++;
        if (firstResultT < 0) {
            firstResultT = t;
            crop = r.get(CaptureResult.SCALER_CROP_REGION);
            firstIntrinsics = r.get(CaptureResult.LENS_INTRINSIC_CALIBRATION);
            firstDistortion = r.get(CaptureResult.LENS_DISTORTION);
        }
        Float fd = r.get(CaptureResult.LENS_FOCUS_DISTANCE);
        Integer af = r.get(CaptureResult.CONTROL_AF_STATE);
        focusD = fd != null ? fd : Float.NaN;
        afState = af != null ? af : -1;
        sb.setLength(0);
        sb.append(t).append(',').append(r.getFrameNumber()).append(',');
        num(r.get(CaptureResult.SENSOR_EXPOSURE_TIME));
        sb.append(',');
        num(r.get(CaptureResult.SENSOR_FRAME_DURATION));
        sb.append(',');
        num(r.get(CaptureResult.SENSOR_ROLLING_SHUTTER_SKEW));
        sb.append(',');
        num(r.get(CaptureResult.SENSOR_SENSITIVITY));
        sb.append(',');
        num(fd);
        sb.append(',');
        num(af);
        sb.append(',');
        num(r.get(CaptureResult.LENS_STATE));
        frames.line(sb);
        if (hasAf && o.focus.equals("once") && locked == null && !stopping) lockFocus(t, afState, fd);
    }

    /** "once": continuous AF runs its start scan; once it reports a passive
     *  focus (>= 1 s in) or at 5 s, an AF trigger locks the lens in place.
     *  the repeating request keeps CONTINUOUS_VIDEO with trigger IDLE, which
     *  holds the lock until a CANCEL that never comes. */
    private void lockFocus(long t, int af, Float fd) {
        double age = (t - firstResultT) / 1e9;
        if (!lockRequested) {
            boolean settled = af == CameraMetadata.CONTROL_AF_STATE_PASSIVE_FOCUSED
                    || af == CameraMetadata.CONTROL_AF_STATE_PASSIVE_UNFOCUSED;
            if ((age >= 1.0 && settled) || age >= 5.0) {
                lockRequested = true;
                try {
                    rb.set(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_START);
                    session.capture(rb.build(), capCb, camH);
                } catch (Exception e) {
                    focusNote = "af lock failed: " + e;
                } finally {
                    rb.set(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_IDLE);
                }
            }
        } else if (af == CameraMetadata.CONTROL_AF_STATE_FOCUSED_LOCKED
                || af == CameraMetadata.CONTROL_AF_STATE_NOT_FOCUSED_LOCKED) {
            try {
                JSONObject j = new JSONObject();
                j.put("t_ns", t);
                j.put("after_first_frame_s", Csv.round(age, 2));
                j.put("focus_diopters", fd != null ? Double.valueOf(fd) : null);
                j.put("af_state", af == CameraMetadata.CONTROL_AF_STATE_FOCUSED_LOCKED ? "focused_locked" : "not_focused_locked");
                locked = j;
            } catch (JSONException ignored) {
            }
            Log.i(TAG, "cam_" + choice.role + ": focus locked at " + fd + " D after " + age + " s");
        }
    }

    // ---- stop + summary ---------------------------------------------------

    void stop() {
        stopping = true;
        CameraCaptureSession s = session;
        if (s != null) {
            try {
                s.stopRepeating();
            } catch (Exception ignored) {
            }
        }
        if (encStarted) {
            try {
                enc.signalEndOfInputStream();
                if (!eos.await(3, TimeUnit.SECONDS)) eosNote = "the encoder gave no end of stream within 3 s";
            } catch (Exception e) {
                eosNote = "end of stream: " + e;
            }
        }
        if (s != null) {
            try {
                s.close();
            } catch (Exception ignored) {
            }
        }
        CameraDevice d = dev;
        if (d != null) d.close();
        if (enc != null) {
            try {
                enc.stop();
            } catch (Exception ignored) {
            }
            enc.release();
        }
        if (mux != null) {
            try {
                if (track >= 0) mux.stop(); // writes the moov index: without it the mp4 is unplayable
            } catch (Exception e) {
                muxError = e.toString();
            }
            mux.release();
        }
        if (raw != null) {
            Csv.untrack(raw);
            rawCh = null;
            try {
                raw.close();
            } catch (IOException ignored) {
            }
            File h = new File(dir, "video.h264");
            if (track >= 0 && muxError == null && failed == null) {
                // the mp4 holds the same frames and is complete now
                //noinspection ResultOfMethodCallIgnored
                h.delete();
                rawState = "deleted after the clean mp4 stop";
            } else if (rawState.startsWith("recording")) {
                rawState = "kept: the mp4 did not stop cleanly (" + h.length() + " bytes)";
            }
        }
        if (encSurface != null) encSurface.release();
        if (preview != null) preview.release();
        Csv.closeQuietly(data);
        Csv.closeQuietly(frames);
        if (camThread != null) camThread.quitSafely();
        if (encThread != null) encThread.quitSafely();
        File v = new File(dir, "video.mp4");
        bytes = v.length();
        if (count == 0) { // don't leave an empty camera dir behind
            for (String f : new String[]{"video.mp4", "video.h264", "data.csv", "frames.csv"}) {
                //noinspection ResultOfMethodCallIgnored
                new File(dir, f).delete();
            }
            //noinspection ResultOfMethodCallIgnored
            dir.delete();
            if (failed == null) failed = "no frames";
        }
    }

    double meanFps() {
        return count > 1 && lastT > firstT ? (count - 1) / ((lastT - firstT) / 1e9) : 0;
    }

    private static String timestampSource(Integer s) {
        if (s == null) return "unknown";
        return s == CameraMetadata.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME
                ? "REALTIME (CLOCK_BOOTTIME, same clock as the imu)" : "UNKNOWN (not comparable to the imu clock!)";
    }

    private static JSONArray rect(Rect r) {
        if (r == null) return null;
        JSONArray j = new JSONArray();
        j.put(r.left).put(r.top).put(r.width()).put(r.height());
        return j;
    }

    /** LENS_INTRINSIC_CALIBRATION lives in pre-correction active array pixels;
     *  the video is the crop region (active array coordinates), center-cut to
     *  the output aspect and scaled to the output size. */
    private JSONObject outputIntrinsics() throws JSONException {
        Rect act = ch.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE);
        Rect pre = ch.get(CameraCharacteristics.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE);
        Rect arr = pre != null ? pre : act;
        if (crop == null || arr == null) return null;
        // the FP6 HAL fills the per-result value with junk (fx doubled, cx = cy
        // = 0) while the static one is sane: take the first that puts the
        // principal point inside the array
        float[] k = null;
        String from = null;
        float[] st = ch.get(CameraCharacteristics.LENS_INTRINSIC_CALIBRATION);
        if (sane(firstIntrinsics, arr)) {
            k = firstIntrinsics;
            from = "first capture result's LENS_INTRINSIC_CALIBRATION";
        } else if (sane(st, arr)) {
            k = st;
            from = "static LENS_INTRINSIC_CALIBRATION (the capture result's value was not usable)";
        }
        // pinhole guess from the focal length and the sensor size, as a cross-check
        float[] fl = ch.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS);
        SizeF ps = ch.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE);
        Size pa = ch.get(CameraCharacteristics.SENSOR_INFO_PIXEL_ARRAY_SIZE);
        double fPhys = fl != null && fl.length > 0 && ps != null && pa != null
                ? fl[0] * pa.getWidth() / ps.getWidth() : Double.NaN;
        if (k == null) {
            if (Double.isNaN(fPhys)) return null;
            k = new float[]{(float) fPhys, (float) fPhys, arr.width() / 2f, arr.height() / 2f};
            from = "focal length / physical sensor size, principal point at the center (no usable "
                    + "LENS_INTRINSIC_CALIBRATION)";
        }
        double cw = crop.width(), chh = crop.height();
        double ex = crop.left + act.left - (pre != null ? pre.left : act.left);
        double ey = crop.top + act.top - (pre != null ? pre.top : act.top);
        double ew = cw, eh = chh;
        if (cw / chh > (double) o.width / o.height) {
            ew = chh * o.width / o.height;
            ex += (cw - ew) / 2;
        } else {
            eh = cw * o.height / o.width;
            ey += (chh - eh) / 2;
        }
        double sx = o.width / ew, sy = o.height / eh;
        JSONObject j = new JSONObject();
        j.put("fx", Csv.round(k[0] * sx, 2));
        j.put("fy", Csv.round(k[1] * sy, 2));
        j.put("cx", Csv.round((k[2] - ex) * sx, 2));
        j.put("cy", Csv.round((k[3] - ey) * sy, 2));
        j.put("size", o.width + "x" + o.height);
        j.put("from", from + ", crop region and output size");
        if (!Double.isNaN(fPhys)) {
            j.put("fx_from_focal_length", Csv.round(fPhys * sx, 2));
            if (Math.abs(k[0] / fPhys - 1) > 0.25)
                j.put("warning", "fx is " + Csv.round(k[0] / fPhys, 2) + "x the focal-length estimate");
        }
        return j;
    }

    private static boolean sane(float[] k, Rect arr) {
        return k != null && k.length >= 4 && k[0] > 0 && k[1] > 0
                && k[2] > 0 && k[2] < arr.width() && k[3] > 0 && k[3] < arr.height();
    }

    private JSONObject characteristics() throws JSONException {
        JSONObject j = new JSONObject();
        Integer facing = ch.get(CameraCharacteristics.LENS_FACING);
        j.put("facing", facing == null ? null : facing == CameraMetadata.LENS_FACING_BACK ? "back"
                : facing == CameraMetadata.LENS_FACING_FRONT ? "front" : "external");
        j.put("sensor_orientation_deg", ch.get(CameraCharacteristics.SENSOR_ORIENTATION));
        j.put("hardware_level", ch.get(CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL));
        j.put("timestamp_source", timestampSource(ch.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE)));
        j.put("capabilities", Csv.arr(ch.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)));
        j.put("pixel_array", String.valueOf(ch.get(CameraCharacteristics.SENSOR_INFO_PIXEL_ARRAY_SIZE)));
        j.put("active_array_ltwh", rect(ch.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)));
        j.put("pre_correction_active_array_ltwh",
                rect(ch.get(CameraCharacteristics.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE)));
        SizeF ps = ch.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE);
        j.put("physical_size_mm", ps == null ? null : ps.getWidth() + "x" + ps.getHeight());
        j.put("focal_lengths_mm", Csv.arr(ch.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)));
        j.put("apertures", Csv.arr(ch.get(CameraCharacteristics.LENS_INFO_AVAILABLE_APERTURES)));
        j.put("intrinsics_fx_fy_cx_cy_s", Csv.arr(ch.get(CameraCharacteristics.LENS_INTRINSIC_CALIBRATION)));
        j.put("distortion_k1_k2_k3_p1_p2", Csv.arr(ch.get(CameraCharacteristics.LENS_DISTORTION)));
        j.put("pose_rotation_xyzw", Csv.arr(ch.get(CameraCharacteristics.LENS_POSE_ROTATION)));
        j.put("pose_translation_m", Csv.arr(ch.get(CameraCharacteristics.LENS_POSE_TRANSLATION)));
        Integer ref = ch.get(CameraCharacteristics.LENS_POSE_REFERENCE);
        j.put("pose_reference", ref == null ? null : ref == CameraMetadata.LENS_POSE_REFERENCE_PRIMARY_CAMERA
                ? "primary_camera" : ref == CameraMetadata.LENS_POSE_REFERENCE_GYROSCOPE ? "gyroscope" : "other(" + ref + ")");
        j.put("min_focus_distance_diopters", ch.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE));
        j.put("hyperfocal_distance_diopters", ch.get(CameraCharacteristics.LENS_INFO_HYPERFOCAL_DISTANCE));
        j.put("focus_distance_calibration", ch.get(CameraCharacteristics.LENS_INFO_FOCUS_DISTANCE_CALIBRATION));
        j.put("ois_modes", Csv.arr(ch.get(CameraCharacteristics.LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION)));
        j.put("physical_camera_ids", new JSONArray(ch.getPhysicalCameraIds()));
        return j;
    }

    JSONObject summary() throws JSONException {
        JSONObject j = new JSONObject();
        j.put("dir", dir.getName());
        j.put("camera_id", choice.id);
        j.put("role", choice.role);
        j.put("codec", "h264");
        j.put("frames", count);
        j.put("mean_fps", count > 1 ? Csv.round(meanFps(), 2) : null);
        j.put("capture_results", results);
        j.put("capture_failures", captureFailures);
        // frames whose encoder pts matched no capture's SENSOR_TIMESTAMP (t_ns
        // then falls back to pts * 1000 - only expected below API 33)
        j.put("unmatched_timestamps", unmatched);
        if (failed != null) j.put("error", failed);
        j.put("timestamps", "SENSOR_TIMESTAMP (start of exposure, first row) ns, source "
                + timestampSource(ch.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE))
                + ". it steps when auto exposure changes the exposure time; t_ns + exposure_ns / 2 "
                + "(frames.csv) is the mid-exposure time, rolling_shutter_skew_ns the first-to-last row delay");
        j.put("fps_range", String.valueOf(fpsRange));
        JSONObject v = new JSONObject();
        v.put("file", "video.mp4");
        v.put("encoder", encoderName);
        v.put("bitrate_mbps", o.bitrateMbps);
        v.put("bytes", bytes);
        v.put("h264_crash_copy", rawState);
        v.put("pts_ns", "data.csv pts_ns = encoder pts relative to the first frame (us resolution); "
                + "the mp4 holds it at its own timescale");
        j.put("video", v);
        JSONObject f = new JSONObject();
        f.put("mode", o.focus);
        f.put("autofocus", hasAf);
        f.put("locked", locked);
        if (focusNote != null) f.put("note", focusNote);
        j.put("focus", f);
        j.put("exposure", o.exposureUs > 0 && exposureNote == null
                ? "manual " + o.exposureUs + " us, iso " + (o.iso > 0 ? o.iso : 400) : "auto");
        j.put("intrinsics_first_result", Csv.arr(firstIntrinsics));
        j.put("distortion_first_result", Csv.arr(firstDistortion));
        j.put("crop_region_ltwh", rect(crop));
        j.put("intrinsics_output", outputIntrinsics());
        j.put("characteristics", characteristics());
        JSONArray notes = new JSONArray();
        for (String n : new String[]{fpsNote, previewNote, exposureNote, eosNote, muxError})
            if (n != null) notes.put(n);
        j.put("notes", notes);
        return j;
    }
}
