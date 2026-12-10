package dev.sph.fp6record;

import org.json.JSONArray;
import org.json.JSONException;

import java.io.BufferedWriter;
import java.io.Closeable;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStreamWriter;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

/** a buffered line writer that never throws from the capture callbacks: the
 *  first write error is kept and reported in meta.json instead.
 *
 *  every open Csv registers itself, so Recorder's flusher can push them all
 *  to the kernel once a second (an app crash then loses at most ~1 s, and
 *  the files can be tailed live) and fsync them every few seconds (power
 *  loss). raw streams written without a buffer (video.h264) only need the
 *  fsync and register with track(). */
final class Csv implements Closeable {
    private static final Set<Csv> OPEN = Collections.newSetFromMap(new ConcurrentHashMap<Csv, Boolean>());
    private static final Set<FileOutputStream> RAW =
            Collections.newSetFromMap(new ConcurrentHashMap<FileOutputStream, Boolean>());

    final File file;
    private final FileOutputStream out;
    private final BufferedWriter w;
    private boolean closed;
    long rows;
    IOException error;

    Csv(File file, String header) throws IOException {
        this.file = file;
        out = new FileOutputStream(file);
        w = new BufferedWriter(new OutputStreamWriter(out, StandardCharsets.UTF_8), 1 << 16);
        w.write(header);
        w.write('\n');
        OPEN.add(this);
    }

    synchronized void line(CharSequence s) {
        if (closed) return;
        try {
            w.append(s).append('\n');
            rows++;
        } catch (IOException e) {
            if (error == null) error = e;
        }
    }

    private synchronized boolean flush() {
        if (closed) return false;
        try {
            w.flush();
            return true;
        } catch (IOException e) {
            if (error == null) error = e;
            return false;
        }
    }

    @Override
    public synchronized void close() {
        if (closed) return;
        closed = true;
        OPEN.remove(this);
        try {
            w.close();
        } catch (IOException e) {
            if (error == null) error = e;
        }
    }

    static void closeQuietly(Csv c) {
        if (c != null) c.close();
    }

    /** flush every open csv; with sync also fsync them and the tracked raw
     *  streams. the fsync runs outside the csv lock so the sensor threads
     *  never wait on the disk. */
    static void flushAll(boolean sync) {
        for (Csv c : OPEN) {
            if (c.flush() && sync) syncQuietly(c.out);
        }
        if (sync) for (FileOutputStream s : RAW) syncQuietly(s);
    }

    static void track(FileOutputStream s) {
        RAW.add(s);
    }

    static void untrack(FileOutputStream s) {
        RAW.remove(s);
    }

    private static void syncQuietly(FileOutputStream s) {
        try {
            s.getFD().sync();
        } catch (IOException ignored) {
            // closed in the meantime: nothing left to sync
        }
    }

    static JSONArray arr(float[] a) throws JSONException {
        if (a == null) return null;
        JSONArray j = new JSONArray();
        for (float f : a) j.put(Float.isNaN(f) || Float.isInfinite(f) ? null : Double.valueOf(f));
        return j;
    }

    static JSONArray arr(int[] a) {
        if (a == null) return null;
        JSONArray j = new JSONArray();
        for (int v : a) j.put(v);
        return j;
    }

    static double round(double v, int digits) {
        double m = Math.pow(10, digits);
        return Math.round(v * m) / m;
    }
}
