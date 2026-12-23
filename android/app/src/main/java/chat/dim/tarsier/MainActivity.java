package chat.dim.tarsier;

import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.os.Bundle;
import android.os.Environment;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;

import java.io.File;

import io.flutter.Log;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;

import chat.dim.c2dm.PushCenter;
import chat.dim.channels.ChannelManager;
import chat.dim.filesys.LocalCache;

public class MainActivity extends FlutterActivity {

    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);

        prepareDirectories(this);

        /* 'chat.dim.CryptoPlugins'
        CryptoPlugins.registerCryptoPlugins();
        Register.prepare();
         */

        System.out.println("initialize flutter channels");
        ChannelManager manager = ChannelManager.getInstance();
        manager.initChannels(flutterEngine.getDartExecutor().getBinaryMessenger());
        // init audio recorder/player
        manager.audioChannel.initAudioPlayer(MainActivity.this);
        manager.audioChannel.initAudioRecorder(MainActivity.this);
        // init the voice-call foreground service (keeps the mic alive
        // while the app is backgrounded / the screen is locked)
        manager.audioChannel.initCallService(MainActivity.this);
    }

    private static void prepareDirectories(Context context) {
        File filesDir = null;
        File cacheDir = null;
        if (Environment.MEDIA_MOUNTED.equals(Environment.getExternalStorageState())) {
            // sdcard found, get external files/cache
            filesDir = context.getExternalFilesDir(null);
            cacheDir = context.getExternalCacheDir();
        }
        if (filesDir == null) {
            filesDir = context.getFilesDir();
            assert filesDir != null : "failed to get files directory";
        }
        if (cacheDir == null) {
            cacheDir = context.getCacheDir();
            assert cacheDir != null : "failed to get cache directory";
        }
        System.out.println("files dir: " + filesDir);
        System.out.println("cache dir: " + cacheDir);

        LocalCache cache = LocalCache.getInstance();
        cache.setCachesDirectory(filesDir.getAbsolutePath());
        cache.setTemporaryDirectory(cacheDir.getAbsolutePath());
    }

    @Override
    protected void onCreate(@Nullable Bundle savedInstanceState) {
        if (isApkInDebug(MainActivity.this)) {
            Log.w("INIT", "Application in DEBUG mode");
        } else {
            chat.dim.utils.Log.LEVEL = chat.dim.utils.Log.RELEASE;
            Log.w("INIT", "Application in RELEASE mode");
        }
        guardPluginThreads();
        super.onCreate(savedInstanceState);
        // report device token
        PushCenter.register(MainActivity.this);
    }

    /// The record plugin's Bluetooth SCO race: a BT device disconnects
    /// between the audio-device event and 'setCommunicationDevice', which
    /// then throws an uncaught 'IllegalArgumentException: invalid portID'
    /// on the plugin's handler thread - killing the process and dropping
    /// the call. Swallow exactly that signature: the audio route simply
    /// stays on the previous device (upstream fix pending in the plugin).
    private static void guardPluginThreads() {
        final Thread.UncaughtExceptionHandler previous = Thread.getDefaultUncaughtExceptionHandler();
        Thread.setDefaultUncaughtExceptionHandler((thread, throwable) -> {
            if (isPluginBluetoothRace(throwable)) {
                Log.w("CALL", "bluetooth SCO race swallowed: " + throwable);
                return;
            }
            if (previous != null) {
                previous.uncaughtException(thread, throwable);
            } else {
                android.os.Process.killProcess(android.os.Process.myPid());
            }
        });
    }

    private static boolean isPluginBluetoothRace(Throwable throwable) {
        if (!(throwable instanceof IllegalArgumentException)) {
            return false;
        }
        String message = throwable.getMessage();
        if (message == null || !message.startsWith("invalid portID")) {
            return false;
        }
        for (StackTraceElement element : throwable.getStackTrace()) {
            if (element.getClassName().startsWith("com.llfbandit.record")) {
                return true;
            }
        }
        return false;
    }

    @Override
    protected void onResume() {
        super.onResume();
        PushCenter.setForeground(true);
        // clear badge & notifications
        PushCenter.cleanup(MainActivity.this);
    }

    @Override
    protected void onPause() {
        super.onPause();
        PushCenter.setForeground(false);
        // clear badge & notifications
        PushCenter.cleanup(MainActivity.this);
    }

    public static boolean isApkInDebug(Context context) {
        try {
            ApplicationInfo info = context.getApplicationInfo();
            return (info.flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0;
        } catch (Exception e) {
            Log.e("INIT", "failed to get debuggable");
            return false;
        }
    }

    static {

        chat.dim.utils.Log.LEVEL = chat.dim.utils.Log.DEVELOP;
        Log.w("INIT", "set Log.LEVEL = DEVELOP");

    }
}
