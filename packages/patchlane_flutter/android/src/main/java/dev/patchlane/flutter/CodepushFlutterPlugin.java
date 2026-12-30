package dev.patchlane.flutter;

import android.app.ActivityManager;
import android.app.ApplicationExitInfo;
import android.content.Context;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;

import androidx.annotation.NonNull;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.MethodChannel.MethodCallHandler;
import io.flutter.plugin.common.MethodChannel.Result;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Tells the Dart side how the previous process of the app ended, from the
 * system's own record of it (ApplicationExitInfo, Android 11 and later): a
 * patch that kills the process leaves no Dart error to report.
 */
public class CodepushFlutterPlugin implements FlutterPlugin, MethodCallHandler {
  // A tombstone holds every thread and the memory around its registers.
  private static final int MAX_TRACE = 8 * 1024 * 1024;

  private MethodChannel channel;
  private Context context;

  @Override
  public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
    context = binding.getApplicationContext();
    channel = new MethodChannel(binding.getBinaryMessenger(), "dev.patchlane/patchlane_flutter");
    channel.setMethodCallHandler(this);
  }

  @Override
  public void onMethodCall(@NonNull MethodCall call, @NonNull Result result) {
    if (!call.method.equals("lastExit")) {
      result.notImplemented();
      return;
    }
    final Integer asked = call.argument("pid");
    final int pid = asked == null ? 0 : asked;
    final Handler main = new Handler(Looper.getMainLooper());
    // The trace is a file of the system's: not read on the platform thread.
    new Thread(() -> {
      Map<String, Object> exit = null;
      try {
        exit = lastExit(pid);
      } catch (Throwable e) {
        // Then nothing is known.
      }
      final Map<String, Object> answer = exit;
      main.post(() -> result.success(answer));
    }, "codepush-exit").start();
  }

  /**
   * The record of the app's main process pid, the newest one of that process
   * when pid is 0: its reason, the system's description of it, and for a
   * native crash on Android 12 and later the tombstone (a protobuf,
   * system/core/debuggerd/proto/tombstone.proto).
   */
  private Map<String, Object> lastExit(int pid) throws Exception {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || context == null) {
      return null;
    }
    ActivityManager manager =
        (ActivityManager) context.getSystemService(Context.ACTIVITY_SERVICE);
    if (manager == null) {
      return null;
    }
    List<ApplicationExitInfo> exits = manager.getHistoricalProcessExitReasons(null, pid, 8);
    String process = context.getPackageName();
    for (ApplicationExitInfo exit : exits) {
      if (!process.equals(exit.getProcessName())) {
        continue;
      }
      Map<String, Object> answer = new HashMap<>();
      answer.put("reason", exit.getReason());
      answer.put("status", exit.getStatus());
      answer.put("description", exit.getDescription());
      answer.put("timestamp", exit.getTimestamp());
      if (exit.getReason() == ApplicationExitInfo.REASON_CRASH_NATIVE
          && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        try (InputStream in = exit.getTraceInputStream()) {
          if (in != null) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buffer = new byte[65536];
            int n;
            while ((n = in.read(buffer)) > 0 && out.size() + n <= MAX_TRACE) {
              out.write(buffer, 0, n);
            }
            answer.put("tombstone", out.toByteArray());
          }
        }
      }
      return answer;
    }
    return null;
  }

  @Override
  public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
    channel.setMethodCallHandler(null);
    channel = null;
    context = null;
  }
}
