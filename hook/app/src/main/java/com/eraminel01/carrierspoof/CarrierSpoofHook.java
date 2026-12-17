package com.eraminel01.carrierspoof;

import android.util.Log;

import java.util.concurrent.atomic.AtomicBoolean;

import io.github.libxposed.api.XposedModule;
import io.github.libxposed.api.XposedModuleInterface.ModuleLoadedParam;
import io.github.libxposed.api.XposedModuleInterface.PackageReadyParam;

/**
 * LSPosed entry point. Runs only in the com.android.phone process (see
 * META-INF/xposed/scope.list) and installs the system-wide telephony hooks.
 */
public class CarrierSpoofHook extends XposedModule {
    public static final String TAG = "CarrierSpoofHook";
    public static final String TARGET_PACKAGE = "com.android.phone";

    private final AtomicBoolean hooksInstalled = new AtomicBoolean(false);

    @Override
    public void onModuleLoaded(ModuleLoadedParam param) {
        log(Log.INFO, TAG, "onModuleLoaded: process=" + param.getProcessName()
                + " framework=" + getFrameworkName() + " (" + getFrameworkVersion()
                + ", code " + getFrameworkVersionCode() + ") api=" + getApiVersion());
    }

    @Override
    public void onPackageReady(PackageReadyParam param) {
        if (param == null || !TARGET_PACKAGE.equals(param.getPackageName())) {
            return;
        }
        if (!hooksInstalled.compareAndSet(false, true)) {
            return;
        }

        log(Log.INFO, TAG, "onPackageReady: " + param.getPackageName());
        ClassLoader cl = param.getClassLoader();
        SpoofProps.attachLogger(this);

        try {
            TelephonyHooks.install(this, cl);
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "TelephonyHooks.install failed", t);
        }

        try {
            SubscriptionHooks.install(this, cl);
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "SubscriptionHooks.install failed", t);
        }

        try {
            TelephonyStateHooks.install(this, cl);
        } catch (Throwable t) {
            log(Log.ERROR, TAG, "TelephonyStateHooks.install failed", t);
        }
    }
}
