package dev.patchlane.flutter;

import android.app.ActivityManager;
import android.app.ApplicationExitInfo;
import android.content.Context;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;

import androidx.annotation.NonNull;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.MethodChannel.MethodCallHandler;
import io.flutter.plugin.common.MethodChannel.Result;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.security.KeyPairGenerator;
import java.security.KeyStore;
import java.security.cert.Certificate;
import java.security.spec.ECGenParameterSpec;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Tells the Dart side how the previous process of the app ended, from the
 * system's own record of it (ApplicationExitInfo, Android 11 and later): a
 * patch that kills the process leaves no Dart error to report. And has the
 * phone's hardware vouch for a report of an installed patch (key attestation).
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
    if (call.method.equals("proof")) {
      final byte[] challenge = call.argument("challenge");
      final Handler main = new Handler(Looper.getMainLooper());
      // The phone's hardware takes from a tenth of a second to a few.
      new Thread(() -> {
        List<byte[]> chain = null;
        try {
          chain = attested(challenge);
        } catch (Throwable e) {
          // Then the phone cannot.
        }
        final Map<String, Object> answer =
            chain == null ? null : Collections.singletonMap("certificates", chain);
        main.post(() -> result.success(answer));
      }, "codepush-proof").start();
      return;
    }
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
   * The certificates of a new key made with challenge, its own first. The key
   * is of no other use: it is deleted right away.
   */
  private static List<byte[]> attested(byte[] challenge) throws Exception {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
      return null;
    }
    String alias = "dev.patchlane.proof." + System.nanoTime();
    KeyStore store = KeyStore.getInstance("AndroidKeyStore");
    store.load(null);
    try {
      KeyPairGenerator generator =
          KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore");
      generator.initialize(new KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
          .setAlgorithmParameterSpec(new ECGenParameterSpec("secp256r1"))
          .setDigests(KeyProperties.DIGEST_SHA256)
          .setAttestationChallenge(challenge)
          .build());
      generator.generateKeyPair();
      Certificate[] chain = store.getCertificateChain(alias);
      if (chain == null || chain.length < 2) {
        return null;
      }
      List<byte[]> out = new ArrayList<>();
      for (Certificate c : chain) {
        out.add(c.getEncoded());
      }
      return out;
    } finally {
      store.deleteEntry(alias);
    }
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
