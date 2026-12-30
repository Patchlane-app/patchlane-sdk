package dev.patchlane.flutter;

import android.app.ActivityManager;
import android.app.ApplicationExitInfo;
import android.content.Context;
import android.os.Build;
import android.os.SystemClock;
import android.util.Log;

import org.json.JSONObject;

import java.io.DataInputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;

/**
 * Keeps a patch that crashed the app from running again.
 *
 * <p>package:patchlane_client counts the launches in a row that ended in a
 * crash with the same patch and drops the patch at its limit (crashLimit, 1
 * unless the app says otherwise). In Dart it learns of a crash in the launch
 * after it, when the engine has put the patch in place again already: the app
 * runs with it once more, and a native patch runs to the end of that process.
 * Here, before the engine starts, the same is decided from what the client
 * left on disk and the system's record of the previous process. A patch at
 * its limit is held back for this launch, which runs the release, and the
 * client drops it for good in start().
 *
 * <p>Nothing is held back without the system's word that the previous
 * process crashed or stopped answering: an app the user closed keeps its
 * patch. Android 11 and later; before that the client decides alone.
 */
final class CodepushGuard {
  // adb shell setprop log.tag.patchlane VERBOSE shows what the guard did.
  private static final String TAG = "patchlane";
  private static final byte[] MAGIC = {0x50, 0x54, 0x4c, 0x43, 0x50, 0x31, 0x0a, 0x00};
  private static final int MAX_HEADER = 64 * 1024;

  private CodepushGuard() {}

  /** Never throws: whatever goes wrong, the launch goes on as without a guard. */
  static void check(Context context) {
    try {
      if (context != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        long start = SystemClock.elapsedRealtimeNanos();
        String did = hold(context);
        if (Log.isLoggable(TAG, Log.VERBOSE)) {
          long micros = (SystemClock.elapsedRealtimeNanos() - start) / 1000;
          Log.v(TAG, "guard: " + did + " (" + micros + " us)");
        }
      }
    } catch (Throwable e) {
      // Then the client decides, one launch later.
    }
  }

  /** Holds the patch back if it is at its limit, and says in a few words what was found. */
  private static String hold(Context context) throws Exception {
    File dir = new File(context.getFilesDir(), "codepush");
    // "<pid> <patch> <crash limit>" of the previous launch, written by the
    // client. One without a limit is of a client that does not know the
    // guard's mark.
    String[] launch = words(new File(dir, "launch"));
    if (launch == null || launch.length < 3) {
      return "no launch to look at";
    }
    int pid = Integer.parseInt(launch[0]);
    int patch = Integer.parseInt(launch[1]);
    int limit = Integer.parseInt(launch[2]);
    if (patch <= 0 || limit <= 0) {
      return "no patch ran";
    }
    // "<patch> <count>": the crashes in a row the client counted before the
    // previous launch.
    int count = 0;
    String[] crashes = words(new File(dir, "crashes"));
    if (crashes != null && crashes.length >= 2 && Integer.parseInt(crashes[0]) == patch) {
      count = Integer.parseInt(crashes[1]);
    }
    if (count + 1 < limit) {
      return "patch " + patch + " is below its limit";
    }
    // What the engine would run of that patch: its native copy, its
    // bytecode. A newer patch the launch that crashed downloaded has not run
    // yet and is left alone. A mark that is there already is the engine's
    // own, of a launch that never became healthy: it runs the release.
    File bootingSnapshot = new File(dir, "booting_snapshot");
    File booting = new File(dir, "booting");
    boolean nativeCopy =
        !bootingSnapshot.exists()
            && new File(new File(dir, "snapshot"), "patch_" + patch + ".snapshot").exists();
    boolean bytecode = !booting.exists() && bytecodePatch(new File(dir, "patch.cpatch")) == patch;
    if (!nativeCopy && !bytecode) {
      return "patch " + patch + " is not stored";
    }
    if (!crashed(context, pid)) {
      return "process " + pid + " did not crash";
    }
    // The engine takes each file for its mark and leaves the patch out; the
    // client reads why.
    byte[] mark = ("crashed " + patch + " " + (count + 1) + "\n").getBytes(StandardCharsets.UTF_8);
    if (nativeCopy) {
      write(bootingSnapshot, mark);
    }
    if (bytecode) {
      write(booting, mark);
    }
    return "held patch " + patch + " back, crash " + (count + 1) + " of " + limit;
  }

  /** Whether the system recorded that the app's process [pid] crashed or stopped answering. */
  private static boolean crashed(Context context, int pid) {
    ActivityManager manager =
        (ActivityManager) context.getSystemService(Context.ACTIVITY_SERVICE);
    if (manager == null) {
      return false;
    }
    List<ApplicationExitInfo> exits = manager.getHistoricalProcessExitReasons(null, pid, 8);
    String process = context.getPackageName();
    for (ApplicationExitInfo exit : exits) {
      if (exit.getPid() != pid || !process.equals(exit.getProcessName())) {
        continue;
      }
      int reason = exit.getReason();
      return reason == ApplicationExitInfo.REASON_CRASH
          || reason == ApplicationExitInfo.REASON_CRASH_NATIVE
          || reason == ApplicationExitInfo.REASON_ANR;
    }
    return false;
  }

  /**
   * The patch number in the header of the stored bytecode container (magic,
   * the header's length as 32 bits little endian, the header as JSON), -1
   * when there is none to read.
   */
  private static int bytecodePatch(File file) {
    if (!file.exists()) {
      return -1;
    }
    try (DataInputStream in = new DataInputStream(new FileInputStream(file))) {
      byte[] magic = new byte[MAGIC.length];
      in.readFully(magic);
      for (int i = 0; i < MAGIC.length; i++) {
        if (magic[i] != MAGIC[i]) {
          return -1;
        }
      }
      int length = Integer.reverseBytes(in.readInt());
      if (length <= 0 || length > MAX_HEADER) {
        return -1;
      }
      byte[] header = new byte[length];
      in.readFully(header);
      return new JSONObject(new String(header, StandardCharsets.UTF_8)).optInt("patch", -1);
    } catch (Exception e) {
      return -1;
    }
  }

  private static void write(File file, byte[] bytes) throws Exception {
    try (FileOutputStream out = new FileOutputStream(file)) {
      out.write(bytes);
    }
  }

  /** The words of a small file, null when there is none. */
  private static String[] words(File file) throws Exception {
    if (!file.exists()) {
      return null;
    }
    // A few words: anything longer is not what the client wrote.
    byte[] buffer = new byte[256];
    int length;
    try (FileInputStream in = new FileInputStream(file)) {
      length = in.read(buffer);
    }
    if (length <= 0) {
      return null;
    }
    String text = new String(buffer, 0, length, StandardCharsets.UTF_8).trim();
    return text.isEmpty() ? null : text.split(" ");
  }
}
