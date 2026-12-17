package com.eraminel01.carrierspoof;

import android.os.Build;
import android.util.Log;

import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.WeakHashMap;
import java.util.concurrent.atomic.AtomicBoolean;

import io.github.libxposed.api.XposedInterface.ExceptionMode;
import io.github.libxposed.api.XposedModule;

/**
 * Hooks SubscriptionInfo construction inside com.android.phone so every
 * SubscriptionInfo parceled to apps carries the spoofed country/MCC/MNC for
 * the SIM slot of that subscription. Carrier/display names are spoofed only
 * when the optional SPOOF_CARRIER_NAME setting is enabled (forwarded through
 * persist.sys.carrier_spoof.carrier_name). Everything is additionally gated
 * by the module-wide enabled flag.
 *
 * <p>Android 14+ uses SubscriptionInfo$Builder: only the slot is recorded from
 * setSimSlotIndex()/the copy constructor and all spoofing is applied in
 * build() right before the original build runs, so setter order does not
 * matter. Android 10-13 (API 29-33) has no Builder: SubscriptionInfo
 * constructors are hooked and the resulting fields are rewritten using the
 * simSlotIndex already stored on the object.
 */
final class SubscriptionHooks {
    private static final String TAG = CarrierSpoofHook.TAG;
    private static final String BUILDER_CLASS = "android.telephony.SubscriptionInfo$Builder";
    private static final String SUBSCRIPTION_INFO_CLASS = "android.telephony.SubscriptionInfo";

    private static final WeakHashMap<Object, Integer> SLOT_BY_BUILDER = new WeakHashMap<>();
    private static final AtomicBoolean INSTALL_ATTEMPTED = new AtomicBoolean(false);

    private SubscriptionHooks() {
    }

    static void install(XposedModule module, ClassLoader cl) {
        if (!INSTALL_ATTEMPTED.compareAndSet(false, true)) {
            return;
        }
        if (Build.VERSION.SDK_INT >= 34) {
            if (installBuilderPath(module, cl)) {
                return;
            }
            module.log(Log.ERROR, TAG,
                    "SubscriptionInfo$Builder path unavailable on API "
                            + Build.VERSION.SDK_INT + "; trying pre-14 hooks");
        }
        installPre14Path(module, cl);
    }

    // ---- Android 14+ Builder path ----

    private static boolean installBuilderPath(XposedModule module, ClassLoader cl) {
        Class<?> builderClass;
        try {
            builderClass = Class.forName(BUILDER_CLASS, false, cl);
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "SubscriptionInfo$Builder not found", t);
            return false;
        }

        Method buildMethod;
        try {
            buildMethod = builderClass.getDeclaredMethod("build");
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "SubscriptionInfo$Builder#build not found", t);
            return false;
        }

        Method setSimSlotIndexMethod = findMethod(builderClass, "setSimSlotIndex", int.class);
        Method setCountryIso = findMethod(builderClass, "setCountryIso", String.class);
        Method setMcc = findMethod(builderClass, "setMcc", String.class);
        Method setMnc = findMethod(builderClass, "setMnc", String.class);
        Method setCarrierName = findMethod(builderClass, "setCarrierName", CharSequence.class);
        Method setDisplayName = findMethod(builderClass, "setDisplayName", CharSequence.class);
        Field builderSlotField = findField(builderClass, "mSimSlotIndex");

        Class<?> infoClass = null;
        Method infoGetSimSlotIndex = null;
        Field infoSlotField = null;
        try {
            infoClass = Class.forName(SUBSCRIPTION_INFO_CLASS, false, cl);
            infoGetSimSlotIndex = findMethod(infoClass, "getSimSlotIndex");
            infoSlotField = findField(infoClass, "mSimSlotIndex");
        } catch (Throwable ignored) {
            // Copy-constructor slot fallback also works via builder field/state.
        }

        final AtomicBoolean loggedBuildError = new AtomicBoolean(false);

        try {
            module.hook(buildMethod)
                    .setExceptionMode(ExceptionMode.PROTECTIVE)
                    .intercept(chain -> {
                        Object builder = null;
                        try {
                            builder = chain.getThisObject();
                            Integer slot = slotOf(builder);
                            if (slot == null && builderSlotField != null) {
                                slot = readIntField(builderSlotField, builder);
                            }
                            applyBuilderSpoof(module, builder, slot, setCountryIso,
                                    setMcc, setMnc, setCarrierName, setDisplayName,
                                    loggedBuildError);
                        } catch (Throwable t) {
                            if (loggedBuildError.compareAndSet(false, true)) {
                                module.log(Log.ERROR, TAG,
                                        "SubscriptionInfo$Builder spoof failed; building original values",
                                        t);
                            }
                        } finally {
                            forgetBuilder(builder);
                        }
                        return chain.proceed();
                    });
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "Failed to hook SubscriptionInfo$Builder#build", t);
            return false;
        }

        if (setSimSlotIndexMethod != null) {
            try {
                module.hook(setSimSlotIndexMethod)
                        .setExceptionMode(ExceptionMode.PROTECTIVE)
                        .intercept(chain -> {
                            Object builder = chain.getThisObject();
                            Object arg = chain.getArg(0);
                            Object result = chain.proceed();
                            if (builder != null && arg instanceof Integer) {
                                int slot = (Integer) arg;
                                if (slot >= 0) {
                                    recordSlot(builder, slot);
                                } else {
                                    forgetBuilder(builder);
                                }
                            }
                            return result;
                        });
            } catch (Throwable t) {
                module.log(Log.ERROR, TAG,
                        "Failed to hook SubscriptionInfo$Builder#setSimSlotIndex", t);
            }
        } else {
            module.log(Log.ERROR, TAG,
                    "SubscriptionInfo$Builder#setSimSlotIndex not found; relying on slot field");
        }

        // Android 17 added Builder(SubscriptionInfo); record the copied slot so
        // build() applies the same per-SIM values even if the field layout changes.
        if (infoClass != null) {
            for (Constructor<?> ctor : builderClass.getDeclaredConstructors()) {
                Class<?>[] params = ctor.getParameterTypes();
                if (params.length != 1 || params[0] != infoClass) {
                    continue;
                }
                final Method getSlotMethod = infoGetSimSlotIndex;
                final Field infoSlot = infoSlotField;
                try {
                    module.hook(ctor)
                            .setExceptionMode(ExceptionMode.PROTECTIVE)
                            .intercept(chain -> {
                                Object info = null;
                                try {
                                    info = chain.getArg(0);
                                } catch (Throwable ignored) {
                                    // Fall through and just run the constructor.
                                }
                                Integer slot = slotOfSubscriptionInfo(
                                        info, getSlotMethod, infoSlot);
                                Object builder = null;
                                try {
                                    builder = chain.getThisObject();
                                } catch (Throwable ignored) {
                                    // Captured after proceed if possible.
                                }
                                Object result = chain.proceed();
                                if (builder == null) {
                                    try {
                                        builder = chain.getThisObject();
                                    } catch (Throwable ignored) {
                                        // No builder reference available.
                                    }
                                }
                                if (builder != null && slot != null && slot >= 0) {
                                    recordSlot(builder, slot);
                                }
                                return result;
                            });
                } catch (Throwable t) {
                    module.log(Log.ERROR, TAG,
                            "Failed to hook SubscriptionInfo$Builder copy constructor", t);
                }
            }
        }

        module.log(Log.INFO, TAG,
                "SubscriptionInfo$Builder hooks installed (slot recorded; spoof applied in build())");
        return true;
    }

    private static void applyBuilderSpoof(XposedModule module, Object builder, Integer slot,
            Method setCountryIso, Method setMcc, Method setMnc,
            Method setCarrierName, Method setDisplayName, AtomicBoolean loggedError) {
        if (builder == null || slot == null || slot < 0 || !SpoofProps.spoofEnabled()) {
            return;
        }
        String iso = SpoofProps.spoofIsoForSlot(slot);
        invokeSetter(module, builder, setCountryIso, iso, "setCountryIso", loggedError);

        String numeric = SpoofProps.spoofNumericForSlot(slot);
        if (numeric != null) {
            String mcc = SpoofProps.mccOf(numeric);
            String mnc = SpoofProps.mncOf(numeric);
            if (mcc != null) {
                invokeSetter(module, builder, setMcc, mcc, "setMcc", loggedError);
            }
            if (mnc != null) {
                invokeSetter(module, builder, setMnc, mnc, "setMnc", loggedError);
            }
        }

        if (SpoofProps.carrierNameSpoofEnabled()) {
            String alpha = SpoofProps.spoofAlphaForSlot(slot);
            if (alpha != null) {
                invokeSetter(module, builder, setCarrierName, alpha,
                        "setCarrierName", loggedError);
                invokeSetter(module, builder, setDisplayName, alpha,
                        "setDisplayName", loggedError);
            }
        }
    }

    private static void invokeSetter(XposedModule module, Object builder, Method setter,
            String value, String name, AtomicBoolean loggedError) {
        if (setter == null || value == null) {
            return;
        }
        try {
            setter.invoke(builder, value);
        } catch (Throwable t) {
            if (loggedError.compareAndSet(false, true)) {
                module.log(Log.ERROR, TAG,
                        "Failed to apply SubscriptionInfo$Builder#" + name
                                + "; keeping original value", t);
            }
        }
    }

    private static Integer slotOfSubscriptionInfo(
            Object info, Method getSimSlotIndex, Field slotField) {
        if (info == null) {
            return null;
        }
        if (getSimSlotIndex != null) {
            try {
                Object value = getSimSlotIndex.invoke(info);
                if (value instanceof Integer) {
                    return (Integer) value;
                }
            } catch (Throwable ignored) {
                // Fall through to field read.
            }
        }
        if (slotField != null) {
            return readIntField(slotField, info);
        }
        return null;
    }

    private static Integer readIntField(Field field, Object target) {
        if (field == null || target == null) {
            return null;
        }
        try {
            Object value = field.get(target);
            return value instanceof Integer ? (Integer) value : null;
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static Method findMethod(Class<?> clazz, String name, Class<?>... params) {
        try {
            Method method = clazz.getDeclaredMethod(name, params);
            try {
                method.setAccessible(true);
            } catch (Throwable ignored) {
                // Public SDK methods remain invocable without setAccessible.
            }
            return method;
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static Field findField(Class<?> clazz, String name) {
        try {
            Field field = clazz.getDeclaredField(name);
            field.setAccessible(true);
            return field;
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static Integer slotOf(Object builder) {
        if (builder == null) {
            return null;
        }
        synchronized (SLOT_BY_BUILDER) {
            return SLOT_BY_BUILDER.get(builder);
        }
    }

    private static void recordSlot(Object builder, int slot) {
        if (builder == null || slot < 0) {
            return;
        }
        synchronized (SLOT_BY_BUILDER) {
            SLOT_BY_BUILDER.put(builder, slot);
        }
    }

    private static void forgetBuilder(Object builder) {
        if (builder == null) {
            return;
        }
        synchronized (SLOT_BY_BUILDER) {
            SLOT_BY_BUILDER.remove(builder);
        }
    }

    // ---- Android 10-13 (API 29-33) pre-Builder path ----

    private static void installPre14Path(XposedModule module, ClassLoader cl) {
        Class<?> infoClass;
        try {
            infoClass = Class.forName(SUBSCRIPTION_INFO_CLASS, false, cl);
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG,
                    "SubscriptionInfo class unavailable; subscription spoofing disabled", t);
            return;
        }

        final Field mccField = findField(infoClass, "mMcc");
        final Field mncField = findField(infoClass, "mMnc");
        final Field isoField = findField(infoClass, "mCountryIso");
        final Field displayNameField = findField(infoClass, "mDisplayName");
        final Field carrierNameField = findField(infoClass, "mCarrierName");
        Field slotField = findField(infoClass, "mSimSlotIndex");
        if (slotField == null) {
            slotField = findField(infoClass, "simSlotIndex");
        }
        final Field resolvedSlotField = slotField;
        final Method slotGetter = findMethod(infoClass, "getSimSlotIndex");

        if (mccField == null && mncField == null && isoField == null
                && displayNameField == null && carrierNameField == null) {
            module.log(Log.ERROR, TAG,
                    "SubscriptionInfo spoof fields unavailable on API "
                            + Build.VERSION.SDK_INT + "; subscription spoofing disabled");
            return;
        }
        if (resolvedSlotField == null && slotGetter == null) {
            module.log(Log.ERROR, TAG,
                    "SubscriptionInfo sim slot field/getter unavailable on API "
                            + Build.VERSION.SDK_INT + "; subscription spoofing disabled");
            return;
        }

        final AtomicBoolean loggedMcc = new AtomicBoolean(false);
        final AtomicBoolean loggedMnc = new AtomicBoolean(false);
        final AtomicBoolean loggedIso = new AtomicBoolean(false);
        final AtomicBoolean loggedDisplay = new AtomicBoolean(false);
        final AtomicBoolean loggedCarrier = new AtomicBoolean(false);

        int installed = 0;
        for (Constructor<?> ctor : infoClass.getDeclaredConstructors()) {
            if (ctor.isSynthetic()) {
                continue;
            }
            try {
                module.hook(ctor)
                        .setExceptionMode(ExceptionMode.PROTECTIVE)
                        .intercept(chain -> {
                            Object self = null;
                            try {
                                self = chain.getThisObject();
                            } catch (Throwable ignored) {
                                // Retried after proceed below.
                            }
                            Object result = chain.proceed();
                            if (self == null) {
                                try {
                                    self = chain.getThisObject();
                                } catch (Throwable ignored) {
                                    // No instance reference available.
                                }
                            }
                            if (self == null) {
                                self = result;
                            }
                            if (self != null && SpoofProps.spoofEnabled()) {
                                applyPre14Spoof(module, self, resolvedSlotField, slotGetter,
                                        mccField, mncField, isoField,
                                        displayNameField, carrierNameField,
                                        loggedMcc, loggedMnc, loggedIso,
                                        loggedDisplay, loggedCarrier);
                            }
                            return result;
                        });
                installed++;
            } catch (Throwable t) {
                module.log(Log.ERROR, TAG,
                        "Failed to hook SubscriptionInfo constructor " + ctor, t);
            }
        }

        if (installed == 0) {
            module.log(Log.ERROR, TAG,
                    "No SubscriptionInfo constructors hooked on API "
                            + Build.VERSION.SDK_INT + "; subscription spoofing disabled");
            return;
        }
        module.log(Log.INFO, TAG,
                "SubscriptionInfo pre-14 hooks installed (API " + Build.VERSION.SDK_INT
                        + ", constructors=" + installed
                        + ", mcc=" + (mccField != null)
                        + ", mnc=" + (mncField != null)
                        + ", iso=" + (isoField != null)
                        + ", display=" + (displayNameField != null)
                        + ", carrier=" + (carrierNameField != null) + ")");
    }

    private static void applyPre14Spoof(XposedModule module, Object info,
            Field slotField, Method slotGetter,
            Field mccField, Field mncField, Field isoField,
            Field displayNameField, Field carrierNameField,
            AtomicBoolean loggedMcc, AtomicBoolean loggedMnc, AtomicBoolean loggedIso,
            AtomicBoolean loggedDisplay, AtomicBoolean loggedCarrier) {
        int slot = readPre14Slot(info, slotField, slotGetter);
        if (slot < 0) {
            return;
        }
        String iso = SpoofProps.spoofIsoForSlot(slot);
        if (iso != null && isoField != null) {
            setPre14Field(module, isoField, info, iso, "mCountryIso", loggedIso);
        }
        String numeric = SpoofProps.spoofNumericForSlot(slot);
        if (numeric != null) {
            String mcc = SpoofProps.mccOf(numeric);
            String mnc = SpoofProps.mncOf(numeric);
            if (mcc != null && mccField != null) {
                setPre14Field(module, mccField, info, mcc, "mMcc", loggedMcc);
            }
            if (mnc != null && mncField != null) {
                setPre14Field(module, mncField, info, mnc, "mMnc", loggedMnc);
            }
        }
        if (SpoofProps.carrierNameSpoofEnabled()) {
            String alpha = SpoofProps.spoofAlphaForSlot(slot);
            if (alpha != null) {
                if (displayNameField != null) {
                    setPre14Field(module, displayNameField, info, alpha,
                            "mDisplayName", loggedDisplay);
                }
                if (carrierNameField != null) {
                    setPre14Field(module, carrierNameField, info, alpha,
                            "mCarrierName", loggedCarrier);
                }
            }
        }
    }

    private static int readPre14Slot(Object info, Field slotField, Method slotGetter) {
        if (slotField != null) {
            try {
                Object value = slotField.get(info);
                if (value instanceof Integer) {
                    return (Integer) value;
                }
            } catch (Throwable ignored) {
                // Fall through to getter.
            }
        }
        if (slotGetter != null) {
            try {
                Object value = slotGetter.invoke(info);
                if (value instanceof Integer) {
                    return (Integer) value;
                }
            } catch (Throwable ignored) {
                // Unknown slot.
            }
        }
        return -1;
    }

    private static void setPre14Field(XposedModule module, Field field, Object target,
            Object value, String name, AtomicBoolean loggedError) {
        try {
            field.set(target, value);
        } catch (Throwable t) {
            if (loggedError.compareAndSet(false, true)) {
                module.log(Log.ERROR, TAG,
                        "Failed to spoof SubscriptionInfo." + name
                                + " via reflection; value may remain unspoofed", t);
            }
        }
    }
}
