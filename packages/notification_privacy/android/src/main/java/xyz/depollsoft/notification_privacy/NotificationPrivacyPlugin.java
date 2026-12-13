package xyz.depollsoft.notification_privacy;

import android.app.KeyguardManager;
import android.content.Context;
import android.util.AtomicFile;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodChannel;

// FCM runs a distinct engine. Read the same app-private, non-backed-up choice
// on every delivery. It contains a random consent epoch and flags, never text.
public final class NotificationPrivacyPlugin implements FlutterPlugin {
    private MethodChannel channel;

    @Override public void onAttachedToEngine(FlutterPluginBinding binding) {
        Context context = binding.getApplicationContext();
        AtomicFile file = new AtomicFile(new File(context.getNoBackupFilesDir(), "agent-notification-v1"));
        channel = new MethodChannel(binding.getBinaryMessenger(), "xyz.depollsoft.monkeyssh/notification_privacy");
        channel.setMethodCallHandler((call, result) -> {
            synchronized (NotificationPrivacyPlugin.class) {
                try {
                    KeyguardManager lock = context.getSystemService(KeyguardManager.class);
                    if ("disable".equals(call.method)) {
                        file.delete();
                        result.success(!file.getBaseFile().exists());
                    } else if (lock == null || lock.isDeviceLocked() || lock.isKeyguardLocked()) {
                        result.error("locked", "Unlock the device first.", null);
                    } else if ("read".equals(call.method)) {
                        result.success(file.getBaseFile().exists()
                            ? new String(file.readFully(), StandardCharsets.UTF_8) : null);
                    } else if ("write".equals(call.method) && call.arguments instanceof String) {
                        FileOutputStream stream = file.startWrite();
                        try {
                            stream.write(((String) call.arguments).getBytes(StandardCharsets.UTF_8));
                            file.finishWrite(stream);
                        } catch (IOException e) {
                            file.failWrite(stream);
                            throw e;
                        }
                        result.success(true);
                    } else {
                        result.notImplemented();
                    }
                } catch (IOException | SecurityException e) {
                    result.error("unavailable", "Notification preferences unavailable.", null);
                }
            }
        });
    }

    @Override public void onDetachedFromEngine(FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
    }
}
