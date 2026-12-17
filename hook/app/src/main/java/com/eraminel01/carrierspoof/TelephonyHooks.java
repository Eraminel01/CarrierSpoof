package com.eraminel01.carrierspoof;

import android.content.Context;
import android.util.Log;

import java.lang.reflect.Method;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;

import io.github.libxposed.api.XposedInterface.ExceptionMode;
import io.github.libxposed.api.XposedInterface.Invoker;
import io.github.libxposed.api.XposedModule;

/**
 * Hooks the server-side telephony methods that compute the network country
 * and the global MCC/MNC configuration from the real cell/network state
 * instead of the gsm.* properties.
 */
final class TelephonyHooks {
    private static final String TAG = CarrierSpoofHook.TAG;
    private static final String PHONE_INTERFACE_MANAGER = "com.android.phone.PhoneInterfaceManager";
    private static final String METHOD_NETWORK_COUNTRY_ISO = "getNetworkCountryIsoForPhone";
    private static final String MCC_TABLE = "com.android.internal.telephony.MccTable";
    private static final String METHOD_UPDATE_MCC_MNC = "updateMccMncConfiguration";

    private TelephonyHooks() {
    }

    static void install(XposedModule module, ClassLoader cl) {
        installNetworkCountryHook(module, cl);
        installMccMncConfigurationHook(module, cl);
    }

    private static void installNetworkCountryHook(XposedModule module, ClassLoader cl) {
        try {
            Class<?> clazz = Class.forName(PHONE_INTERFACE_MANAGER, false, cl);
            Method method = clazz.getDeclaredMethod(METHOD_NETWORK_COUNTRY_ISO, int.class);
            module.hook(method)
                    .setExceptionMode(ExceptionMode.PROTECTIVE)
                    .intercept(chain -> {
                        Object original = chain.proceed();
                        if (!SpoofProps.spoofEnabled()) {
                            return original;
                        }
                        int phoneId;
                        try {
                            phoneId = (Integer) chain.getArg(0);
                        } catch (Throwable ignored) {
                            return original;
                        }
                        // getNetworkCountryIsoForPhone(int) takes a phoneId
                        // (PhoneFactory.getPhone(phoneId)), which normally maps
                        // 1:1 to the SIM slot but is not guaranteed for every
                        // eSIM/multi-slot layout. SpoofProps resolves the exact
                        // slot when configured (network property preferred),
                        // treats -1 as the default slot, falls back to the first
                        // configured slot when phoneId is out of range, and
                        // returns null (original value) when not configured.
                        String spoof = SpoofProps.spoofIsoForPhone(phoneId);
                        return spoof != null ? spoof : original;
                    });
            module.log(Log.INFO, TAG, "PhoneInterfaceManager hook installed");
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "Failed to install PhoneInterfaceManager hook", t);
        }
    }

    private static String currentSpoofNumeric() {
        return SpoofProps.spoofNumeric();
    }

    /**
     * ServiceStateTracker passes the real operator numeric (MCC+MNC) to
     * MccTable.updateMccMncConfiguration(), which updates the global Android
     * Configuration and debug.tracing.{mcc,mnc}. Resource qualifiers such as
     * Wallet's mcc250 branding are selected from that Configuration, so spoof
     * the numeric forwarded to ActivityManager to keep it consistent with the
     * spoofed gsm.* properties. Network-facing consumers without slot context
     * use the deterministic first configured slot (network property preferred).
     *
     * <p>The watcher is started at install time (and is also woken by the first
     * observed MccTable call) so WebUI edits made after boot still propagate
     * even if no later MccTable call occurs. When the module is disabled or
     * the spoofed numeric disappears, the watcher restores the last observed
     * real numeric into the global Configuration instead of leaving a stale
     * spoofed value. The last applied value is only recorded after the
     * original/invoker call succeeds.
     */
    private static void installMccMncConfigurationHook(XposedModule module, ClassLoader cl) {
        try {
            Class<?> clazz = Class.forName(MCC_TABLE, false, cl);
            Method method = clazz.getDeclaredMethod(
                    METHOD_UPDATE_MCC_MNC, Context.class, String.class);
            MccSync sync = new MccSync(module, method);
            module.hook(method)
                    .setExceptionMode(ExceptionMode.PROTECTIVE)
                    .intercept(chain -> {
                        Object contextArg;
                        String originalArg;
                        try {
                            contextArg = chain.getArg(0);
                            originalArg = (String) chain.getArg(1);
                        } catch (Throwable ignored) {
                            return chain.proceed();
                        }
                        sync.noteObserved(contextArg, originalArg);
                        String spoof = currentSpoofNumeric();
                        boolean hasOriginal = originalArg != null && !originalArg.isEmpty();
                        if (spoof != null && contextArg instanceof Context && hasOriginal) {
                            Object result = chain.proceed(new Object[]{contextArg, spoof});
                            // Record only after the call actually succeeded.
                            sync.noteApplied(originalArg, spoof);
                            return result;
                        }
                        Object result = chain.proceed();
                        if (hasOriginal) {
                            sync.noteAppliedOriginal(originalArg);
                        }
                        return result;
                    });
            // Start the watcher immediately so later config changes are
            // observed even if MccTable is never called again in this process.
            sync.startWatcher();
            module.log(Log.INFO, TAG, "MccTable hook installed");
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "Failed to install MccTable hook", t);
        }
    }

    private static final class MccSync implements Runnable {
        private static final long POLL_INTERVAL_MS = 5000L;
        private static final long MAX_BACKOFF_MS = 60000L;

        private final XposedModule module;
        private final Method method;
        private volatile Invoker<?, Method> invoker;
        private final AtomicReference<Context> contextRef = new AtomicReference<>();
        private final AtomicBoolean started = new AtomicBoolean(false);
        private final AtomicBoolean loggedFirstOverride = new AtomicBoolean(false);
        private final AtomicBoolean loggedFallbackContextFailure = new AtomicBoolean(false);
        private final Object stateLock = new Object();
        private volatile String lastApplied;
        // Last real value passed to MccTable by telephony, kept independently
        // of the spoofed value so disabling can restore it.
        private volatile String lastOriginal;
        private Method currentApplicationMethod;
        private boolean applicationLookupDone;

        MccSync(XposedModule module, Method method) {
            this.module = module;
            this.method = method;
        }

        void startWatcher() {
            if (started.compareAndSet(false, true)) {
                Thread thread = new Thread(this, "CarrierSpoofMccSync");
                thread.setDaemon(true);
                thread.start();
            }
        }

        private Invoker<?, Method> invoker() {
            Invoker<?, Method> inv = invoker;
            if (inv == null) {
                inv = module.getInvoker(method);
                inv.setType(Invoker.Type.ORIGIN);
                invoker = inv;
            }
            return inv;
        }

        /**
         * Called for every observed MccTable call, regardless of whether a
         * spoof value is available yet. Captures the first Context, remembers
         * the real original value, and ensures the watcher is running.
         */
        void noteObserved(Object contextArg, String originalArg) {
            if (contextArg instanceof Context) {
                contextRef.compareAndSet(null, (Context) contextArg);
            }
            startWatcher();
            if (originalArg != null && !originalArg.isEmpty()) {
                synchronized (stateLock) {
                    lastOriginal = originalArg;
                }
            }
        }

        void noteApplied(String originalArg, String spoof) {
            synchronized (stateLock) {
                if (originalArg != null && !originalArg.isEmpty()) {
                    lastOriginal = originalArg;
                }
                lastApplied = spoof;
            }
            if (loggedFirstOverride.compareAndSet(false, true)) {
                module.log(Log.INFO, TAG,
                        "MccTable.updateMccMncConfiguration: '" + originalArg
                                + "' -> '" + spoof + "'");
            }
        }

        void noteAppliedOriginal(String originalArg) {
            if (originalArg == null || originalArg.isEmpty()) {
                return;
            }
            synchronized (stateLock) {
                lastOriginal = originalArg;
                lastApplied = originalArg;
            }
        }

        /**
         * Fallback Context lookup for the common case where MccTable was not
         * called yet in this process. ActivityThread.currentApplication() is
         * hidden but returns the phone process Application once created.
         */
        private Context fallbackContext() {
            Context existing = contextRef.get();
            if (existing != null) {
                return existing;
            }
            synchronized (this) {
                if (!applicationLookupDone) {
                    applicationLookupDone = true;
                    try {
                        Class<?> activityThread = Class.forName("android.app.ActivityThread");
                        Method currentApplication =
                                activityThread.getDeclaredMethod("currentApplication");
                        currentApplication.setAccessible(true);
                        currentApplicationMethod = currentApplication;
                    } catch (Throwable t) {
                        if (loggedFallbackContextFailure.compareAndSet(false, true)) {
                            module.log(Log.INFO, TAG,
                                    "ActivityThread.currentApplication lookup failed;"
                                            + " waiting for MccTable call to capture Context",
                                    t);
                        }
                    }
                }
            }
            Method lookup = currentApplicationMethod;
            if (lookup == null) {
                return contextRef.get();
            }
            try {
                Object application = lookup.invoke(null);
                if (application instanceof Context) {
                    contextRef.compareAndSet(null, (Context) application);
                }
            } catch (Throwable t) {
                if (loggedFallbackContextFailure.compareAndSet(false, true)) {
                    module.log(Log.INFO, TAG,
                            "ActivityThread.currentApplication failed;"
                                    + " waiting for MccTable call to capture Context", t);
                }
            }
            return contextRef.get();
        }

        @Override
        public void run() {
            long delayMs = POLL_INTERVAL_MS;
            int consecutiveFailures = 0;
            while (!Thread.currentThread().isInterrupted()) {
                try {
                    Thread.sleep(delayMs);
                } catch (InterruptedException e) {
                    return;
                }
                try {
                    Context context = fallbackContext();
                    if (context == null) {
                        delayMs = POLL_INTERVAL_MS;
                        continue;
                    }
                    String spoof = currentSpoofNumeric();
                    String previous;
                    String original;
                    synchronized (stateLock) {
                        previous = lastApplied;
                        original = lastOriginal;
                    }
                    // Disabled/no spoof value: fall back to the last real
                    // original so a stale spoofed MCC/MNC is not left behind.
                    String desired = spoof != null ? spoof : original;
                    if (desired == null || desired.isEmpty()) {
                        delayMs = POLL_INTERVAL_MS;
                        continue;
                    }
                    if (desired.equals(previous)) {
                        delayMs = POLL_INTERVAL_MS;
                        continue;
                    }
                    invoker().invoke(null, context, desired);
                    synchronized (stateLock) {
                        lastApplied = desired;
                    }
                    if (consecutiveFailures > 0) {
                        module.log(Log.INFO, TAG,
                                "MccTable sync recovered after " + consecutiveFailures
                                        + " failure(s)");
                    }
                    consecutiveFailures = 0;
                    delayMs = POLL_INTERVAL_MS;
                    if (spoof == null) {
                        module.log(Log.INFO, TAG,
                                "MccTable sync: restored original '" + desired
                                        + "' (was '" + previous + "')");
                    } else {
                        module.log(Log.INFO, TAG,
                                "MccTable sync: '" + previous + "' -> '" + desired + "'");
                    }
                } catch (Throwable t) {
                    consecutiveFailures++;
                    int shift = Math.min(consecutiveFailures - 1, 5);
                    delayMs = Math.min(MAX_BACKOFF_MS, POLL_INTERVAL_MS * (1L << shift));
                    if (consecutiveFailures <= 3 || consecutiveFailures % 30 == 0) {
                        module.log(Log.ERROR, TAG,
                                "MccTable sync failed (attempt " + consecutiveFailures
                                        + ", retry in " + delayMs + "ms)", t);
                    }
                }
            }
        }
    }
}
