package com.eraminel01.carrierspoof;

import android.os.Parcel;
import android.util.Log;

import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;

import io.github.libxposed.api.XposedInterface.ExceptionMode;
import io.github.libxposed.api.XposedModule;

/**
 * Hooks the telephony state objects built inside com.android.phone so the
 * spoofed MCC/MNC and operator alpha also reach ServiceState, CellIdentity,
 * CellInfo and TelephonyRegistry dumps instead of only the gsm.* properties
 * and SubscriptionInfo.
 *
 * <p>Slot context (H1): ServiceState, CellIdentity and NetworkRegistrationInfo
 * carry no phone/slot id in their constructors or parceling paths. To avoid
 * always reporting SIM1 values in global consumers when SIM2 is configured
 * separately, per-phone context is tracked best-effort:
 * <ul>
 *   <li>{@code Phone.getServiceState()} records the returned ServiceState
 *       identity against the phone's slot, and the ServiceState copy
 *       constructor propagates that mapping.</li>
 *   <li>{@code Phone.getPhoneId()} leaves a short-lived per-thread slot hint
 *       used by CellIdentity/NetworkRegistrationInfo constructors and alpha
 *       setters when they run synchronously on that phone's call path.</li>
 * </ul>
 * When no slot context is available the deterministic first-configured-slot
 * selection is used (network property preferred). Fully reliable per-object
 * slot mapping for every CellIdentity/NetworkRegistrationInfo construction
 * site is not implemented because those objects cross many AOSP internal
 * call sites whose signatures vary between Android 10 and 17; hooking all of
 * them would be fragile in com.android.phone. All hooks are optional and
 * exception-safe, falling back to the original behavior.
 */
final class TelephonyStateHooks {
    private static final String TAG = CarrierSpoofHook.TAG;
    private static final String CELL_IDENTITY = "android.telephony.CellIdentity";
    private static final String SERVICE_STATE = "android.telephony.ServiceState";
    private static final String NETWORK_REGISTRATION_INFO =
            "android.telephony.NetworkRegistrationInfo";
    private static final String PHONE_CLASS = "com.android.internal.telephony.Phone";

    private TelephonyStateHooks() {
    }

    static void install(XposedModule module, ClassLoader cl) {
        installPhoneSlotHooks(module, cl);
        installCellIdentityHook(module, cl);
        installServiceStateHooks(module, cl);
        installNetworkRegistrationInfoHooks(module, cl);
    }

    private static boolean nonEmpty(String value) {
        return value != null && !value.isEmpty();
    }

    // ---- Best-effort per-phone slot context (H1) ----

    private static void installPhoneSlotHooks(XposedModule module, ClassLoader cl) {
        Class<?> phoneClass;
        try {
            phoneClass = Class.forName(PHONE_CLASS, false, cl);
        } catch (Throwable t) {
            module.log(Log.WARN, TAG,
                    "Phone class unavailable; per-phone slot tracking disabled", t);
            return;
        }

        Method getPhoneId = null;
        try {
            getPhoneId = phoneClass.getDeclaredMethod("getPhoneId");
            getPhoneId.setAccessible(true);
        } catch (Throwable t) {
            module.log(Log.WARN, TAG,
                    "Phone#getPhoneId unavailable; relying on deterministic slot fallback", t);
        }

        if (getPhoneId != null) {
            try {
                module.hook(getPhoneId)
                        .setExceptionMode(ExceptionMode.PROTECTIVE)
                        .intercept(chain -> {
                            Object result = chain.proceed();
                            if (result instanceof Integer) {
                                int phoneId = (Integer) result;
                                if (phoneId >= 0) {
                                    SpoofProps.noteThreadPhoneId(phoneId);
                                }
                            }
                            return result;
                        });
                module.log(Log.INFO, TAG, "Phone#getPhoneId slot hint hook installed");
            } catch (Throwable t) {
                module.log(Log.WARN, TAG, "Failed to hook Phone#getPhoneId", t);
            }
        }

        Method getServiceState = null;
        try {
            getServiceState = phoneClass.getDeclaredMethod("getServiceState");
        } catch (Throwable t) {
            module.log(Log.WARN, TAG,
                    "Phone#getServiceState unavailable; ServiceState slot tracking limited", t);
        }
        if (getServiceState != null) {
            final Method idMethod = getPhoneId;
            try {
                module.hook(getServiceState)
                        .setExceptionMode(ExceptionMode.PROTECTIVE)
                        .intercept(chain -> {
                            int slot = -1;
                            if (idMethod != null) {
                                try {
                                    Object self = chain.getThisObject();
                                    if (self != null) {
                                        Object id = idMethod.invoke(self);
                                        if (id instanceof Integer) {
                                            slot = (Integer) id;
                                        }
                                    }
                                } catch (Throwable ignored) {
                                    // Fall back to whatever context exists.
                                }
                            }
                            Integer previous = slot >= 0
                                    ? SpoofProps.pushScopedSlot(slot) : null;
                            try {
                                Object result = chain.proceed();
                                if (result != null) {
                                    Integer effective = slot >= 0
                                            ? Integer.valueOf(slot)
                                            : SpoofProps.currentThreadSlot();
                                    if (effective != null) {
                                        SpoofProps.recordObjectSlot(result, effective);
                                    }
                                }
                                return result;
                            } finally {
                                if (slot >= 0) {
                                    SpoofProps.popScopedSlot(previous);
                                }
                            }
                        });
                module.log(Log.INFO, TAG,
                        "Phone#getServiceState slot tracking hook installed");
            } catch (Throwable t) {
                module.log(Log.WARN, TAG, "Failed to hook Phone#getServiceState", t);
            }
        }
    }

    // ---- CellIdentity ----

    private static void installCellIdentityHook(XposedModule module, ClassLoader cl) {
        Class<?> clazz;
        try {
            clazz = Class.forName(CELL_IDENTITY, false, cl);
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "CellIdentity not found", t);
            return;
        }
        int installed = 0;
        // Keep each hook installation independent: a constructor signature
        // change must not prevent the alpha setters from being installed.
        if (hookCellIdentityConstructor(module, clazz)) {
            installed++;
        }
        installed += hookCellAlphaSetter(module, clazz, "setOperatorAlphaLong");
        installed += hookCellAlphaSetter(module, clazz, "setOperatorAlphaShort");
        module.log(Log.INFO, TAG, "CellIdentity hooks installed: " + installed);
    }

    /**
     * CellIdentity has no slot/phone id at construction. Use the current
     * thread's per-phone slot hint when available, otherwise the deterministic
     * global first-configured-slot selection. Constructor-time spoofing is kept
     * because mMccStr/mMncStr are final and cannot be temporarily swapped at
     * the parcel boundary like ServiceState fields.
     */
    private static boolean hookCellIdentityConstructor(XposedModule module, Class<?> clazz) {
        try {
            Constructor<?> ctor = clazz.getDeclaredConstructor(
                    String.class, int.class, String.class, String.class,
                    String.class, String.class);
            module.hook(ctor)
                    .setExceptionMode(ExceptionMode.PROTECTIVE)
                    .intercept(chain -> {
                        if (!SpoofProps.spoofEnabled()) {
                            return chain.proceed();
                        }
                        Object[] args = chain.getArgs().toArray(new Object[0]);
                        boolean changed = false;
                        Integer slot = SpoofProps.currentThreadSlot();
                        String numeric = slot != null
                                ? SpoofProps.spoofNetworkNumericForSlot(slot)
                                : SpoofProps.spoofNumeric();
                        if (numeric != null) {
                            String mcc = SpoofProps.mccOf(numeric);
                            String mnc = SpoofProps.mncOf(numeric);
                            String origMcc = args[2] instanceof String ? (String) args[2] : null;
                            String origMnc = args[3] instanceof String ? (String) args[3] : null;
                            if (mcc != null && mnc != null
                                    && nonEmpty(origMcc) && nonEmpty(origMnc)) {
                                args[2] = mcc;
                                args[3] = mnc;
                                changed = true;
                            }
                        }
                        String alpha = slot != null
                                ? SpoofProps.spoofNetworkAlphaForSlot(slot)
                                : SpoofProps.spoofAlpha();
                        if (alpha != null) {
                            String origLong = args[4] instanceof String ? (String) args[4] : null;
                            String origShort = args[5] instanceof String ? (String) args[5] : null;
                            if (nonEmpty(origLong)) {
                                args[4] = alpha;
                                changed = true;
                            }
                            if (nonEmpty(origShort)) {
                                args[5] = alpha;
                                changed = true;
                            }
                        }
                        return changed ? chain.proceed(args) : chain.proceed();
                    });
            return true;
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "Failed to hook CellIdentity constructor", t);
            return false;
        }
    }

    private static int hookCellAlphaSetter(XposedModule module, Class<?> clazz, String name) {
        try {
            Method method = clazz.getDeclaredMethod(name, String.class);
            module.hook(method)
                    .setExceptionMode(ExceptionMode.PROTECTIVE)
                    .intercept(chain -> {
                        if (!SpoofProps.spoofEnabled()) {
                            return chain.proceed();
                        }
                        Integer slot = SpoofProps.currentThreadSlot();
                        String alpha = slot != null
                                ? SpoofProps.spoofNetworkAlphaForSlot(slot)
                                : SpoofProps.spoofAlpha();
                        String original = chain.getArg(0) instanceof String
                                ? (String) chain.getArg(0) : null;
                        if (alpha != null && nonEmpty(original)) {
                            return chain.proceed(new Object[]{alpha});
                        }
                        return chain.proceed();
                    });
            return 1;
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "Failed to hook CellIdentity#" + name, t);
            return 0;
        }
    }

    // ---- ServiceState ----

    private static Field optionalField(Class<?> clazz, String name) {
        try {
            Field field = clazz.getDeclaredField(name);
            field.setAccessible(true);
            return field;
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static final class FieldGroup {
        final Field alphaLong;
        final Field alphaShort;
        final Field alphaLongRaw;
        final Field alphaShortRaw;
        final Field numeric;

        FieldGroup(Field alphaLong, Field alphaShort, Field alphaLongRaw,
                Field alphaShortRaw, Field numeric) {
            this.alphaLong = alphaLong;
            this.alphaShort = alphaShort;
            this.alphaLongRaw = alphaLongRaw;
            this.alphaShortRaw = alphaShortRaw;
            this.numeric = numeric;
        }

        boolean hasAny() {
            return alphaLong != null || alphaShort != null || alphaLongRaw != null
                    || alphaShortRaw != null || numeric != null;
        }
    }

    private static final class SavedField {
        final Field field;
        final String original;

        SavedField(Field field, String original) {
            this.field = field;
            this.original = original;
        }
    }

    private static String getString(Field field, Object target) throws IllegalAccessException {
        if (field == null || target == null) {
            return null;
        }
        Object value = field.get(target);
        return value instanceof String ? (String) value : null;
    }

    private static void saveAndSet(List<SavedField> saved, Field field, Object target,
            String value) throws IllegalAccessException {
        if (field == null) {
            return;
        }
        String original = getString(field, target);
        saved.add(new SavedField(field, original));
        field.set(target, value);
    }

    private static void restoreFields(XposedModule module, List<SavedField> saved,
            Object target, AtomicBoolean loggedRestoreError) {
        for (int i = saved.size() - 1; i >= 0; i--) {
            SavedField entry = saved.get(i);
            try {
                entry.field.set(target, entry.original);
            } catch (Throwable t) {
                if (loggedRestoreError.compareAndSet(false, true)) {
                    module.log(Log.ERROR, TAG,
                            "Failed to restore ServiceState field " + entry.field.getName()
                                    + " after parceling; state may remain spoofed until next update",
                            t);
                }
            }
        }
    }

    private static List<FieldGroup> discoverServiceStateFields(XposedModule module,
            Class<?> clazz) {
        List<FieldGroup> groups = new ArrayList<>();

        // Android 11+ unified layout.
        Field operatorLong = optionalField(clazz, "mOperatorAlphaLong");
        Field operatorShort = optionalField(clazz, "mOperatorAlphaShort");
        Field operatorLongRaw = optionalField(clazz, "mOperatorAlphaLongRaw");
        Field operatorShortRaw = optionalField(clazz, "mOperatorAlphaShortRaw");
        Field operatorNumeric = optionalField(clazz, "mOperatorNumeric");
        FieldGroup unified = new FieldGroup(operatorLong, operatorShort,
                operatorLongRaw, operatorShortRaw, operatorNumeric);
        if (unified.hasAny()) {
            groups.add(unified);
        }

        // Android 10 split voice/data layout.
        FieldGroup voice = new FieldGroup(
                optionalField(clazz, "mVoiceOperatorAlphaLong"),
                optionalField(clazz, "mVoiceOperatorAlphaShort"),
                optionalField(clazz, "mVoiceOperatorAlphaLongRaw"),
                optionalField(clazz, "mVoiceOperatorAlphaShortRaw"),
                optionalField(clazz, "mVoiceOperatorNumeric"));
        if (voice.hasAny()) {
            groups.add(voice);
        }
        FieldGroup data = new FieldGroup(
                optionalField(clazz, "mDataOperatorAlphaLong"),
                optionalField(clazz, "mDataOperatorAlphaShort"),
                optionalField(clazz, "mDataOperatorAlphaLongRaw"),
                optionalField(clazz, "mDataOperatorAlphaShortRaw"),
                optionalField(clazz, "mDataOperatorNumeric"));
        if (data.hasAny()) {
            groups.add(data);
        }

        if (groups.isEmpty()) {
            module.log(Log.ERROR, TAG,
                    "ServiceState operator fields unavailable (neither unified mOperator* nor"
                            + " voice/data mVoiceOperator*/mDataOperator* found);"
                            + " writeToParcel hook not installed");
        } else {
            module.log(Log.INFO, TAG, "ServiceState field layout: "
                    + (unified.hasAny() ? "unified" : "")
                    + (voice.hasAny() || data.hasAny()
                            ? (unified.hasAny() ? "+" : "") + "voice/data" : ""));
        }
        return groups;
    }

    private static void installServiceStateSlotConstructors(XposedModule module, Class<?> clazz) {
        for (Constructor<?> ctor : clazz.getDeclaredConstructors()) {
            if (ctor.isSynthetic()) {
                continue;
            }
            Class<?>[] params = ctor.getParameterTypes();
            final boolean copyCtor = params.length == 1 && params[0] == clazz;
            final boolean defaultCtor = params.length == 0;
            if (!copyCtor && !defaultCtor) {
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
                                // Captured after proceed if possible.
                            }
                            Integer slot = null;
                            if (copyCtor) {
                                try {
                                    Object source = chain.getArg(0);
                                    if (source != null) {
                                        slot = SpoofProps.slotForObject(source);
                                    }
                                } catch (Throwable ignored) {
                                    // Fall back to thread context.
                                }
                            }
                            if (slot == null) {
                                slot = SpoofProps.currentThreadSlot();
                            }
                            Object result = chain.proceed();
                            if (self == null) {
                                try {
                                    self = chain.getThisObject();
                                } catch (Throwable ignored) {
                                    // No instance reference available.
                                }
                            }
                            if (self == null && result != null) {
                                self = result;
                            }
                            if (self != null && slot != null) {
                                SpoofProps.recordObjectSlot(self, slot);
                            }
                            return result;
                        });
            } catch (Throwable t) {
                module.log(Log.WARN, TAG,
                        "Failed to hook ServiceState constructor " + ctor, t);
            }
        }
    }

    /**
     * ServiceState operator fields are used internally by ServiceStateTracker
     * for roaming/HPLMN/carrier-name decisions, so they must stay real inside
     * the phone process. Instead of mutating live state, temporarily swap the
     * private non-final fields around ServiceState.writeToParcel(Parcel, int)
     * so every copy parceled to apps and other processes carries the spoofed
     * operator alpha/numeric. Originals are restored in finally (with failures
     * logged), and the swap is synchronized on the ServiceState instance.
     * Both the unified Android 11+ field layout and the Android 10 split
     * voice/data layout are supported.
     */
    private static void installServiceStateHooks(XposedModule module, ClassLoader cl) {
        Class<?> clazz;
        try {
            clazz = Class.forName(SERVICE_STATE, false, cl);
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "ServiceState not found", t);
            return;
        }
        installServiceStateSlotConstructors(module, clazz);

        final List<FieldGroup> groups = discoverServiceStateFields(module, clazz);
        if (groups.isEmpty()) {
            return;
        }
        try {
            Method writeToParcel = clazz.getDeclaredMethod(
                    "writeToParcel", Parcel.class, int.class);
            final AtomicBoolean loggedSetupError = new AtomicBoolean(false);
            final AtomicBoolean loggedRestoreError = new AtomicBoolean(false);
            module.hook(writeToParcel)
                    .setExceptionMode(ExceptionMode.PROTECTIVE)
                    .intercept(chain -> {
                        Object self = chain.getThisObject();
                        if (self == null || !SpoofProps.spoofEnabled()) {
                            return chain.proceed();
                        }
                        Integer slot = SpoofProps.slotForObject(self);
                        String alpha = slot != null
                                ? SpoofProps.spoofNetworkAlphaForSlot(slot)
                                : SpoofProps.spoofAlpha();
                        String numeric = slot != null
                                ? SpoofProps.spoofNetworkNumericForSlot(slot)
                                : SpoofProps.spoofNumeric();
                        if (alpha == null && numeric == null) {
                            return chain.proceed();
                        }
                        synchronized (self) {
                            List<SavedField> saved = new ArrayList<>();
                            try {
                                for (FieldGroup group : groups) {
                                    if (alpha != null) {
                                        String curLong = getString(group.alphaLong, self);
                                        String curShort = getString(group.alphaShort, self);
                                        if (nonEmpty(curLong) || nonEmpty(curShort)) {
                                            saveAndSet(saved, group.alphaLong, self, alpha);
                                            saveAndSet(saved, group.alphaShort, self, alpha);
                                        }
                                        if (nonEmpty(getString(group.alphaLongRaw, self))) {
                                            saveAndSet(saved, group.alphaLongRaw, self, alpha);
                                        }
                                        if (nonEmpty(getString(group.alphaShortRaw, self))) {
                                            saveAndSet(saved, group.alphaShortRaw, self, alpha);
                                        }
                                    }
                                    if (numeric != null && group.numeric != null
                                            && nonEmpty(getString(group.numeric, self))) {
                                        saveAndSet(saved, group.numeric, self, numeric);
                                    }
                                }
                            } catch (Throwable t) {
                                restoreFields(module, saved, self, loggedRestoreError);
                                if (loggedSetupError.compareAndSet(false, true)) {
                                    module.log(Log.ERROR, TAG,
                                            "ServiceState.writeToParcel spoof failed;"
                                                    + " forwarding original", t);
                                }
                                return chain.proceed();
                            }
                            if (saved.isEmpty()) {
                                return chain.proceed();
                            }
                            try {
                                return chain.proceed();
                            } finally {
                                restoreFields(module, saved, self, loggedRestoreError);
                            }
                        }
                    });
            module.log(Log.INFO, TAG,
                    "ServiceState.writeToParcel hook installed (alpha/numeric spoofed at parcel boundary)");
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "Failed to hook ServiceState.writeToParcel", t);
        }
    }

    // ---- NetworkRegistrationInfo ----

    private static boolean matchesNriConstructor(Constructor<?> ctor) {
        if (ctor.isSynthetic()) {
            return false;
        }
        Class<?>[] params = ctor.getParameterTypes();
        return params.length >= 9
                && params[8] == String.class
                && CELL_IDENTITY.equals(params[7].getName());
    }

    private static void installNetworkRegistrationInfoHooks(XposedModule module, ClassLoader cl) {
        Class<?> clazz;
        try {
            clazz = Class.forName(NETWORK_REGISTRATION_INFO, false, cl);
        } catch (Throwable t) {
            module.log(Log.ERROR, TAG, "NetworkRegistrationInfo not found", t);
            return;
        }

        // Public voice/data constructors delegate to a private canonical
        // constructor; hooking both paths would rewrite rplmn twice per
        // construction. Prefer the private canonical constructor when present.
        List<Constructor<?>> matching = new ArrayList<>();
        Constructor<?> canonical = null;
        for (Constructor<?> ctor : clazz.getDeclaredConstructors()) {
            if (!matchesNriConstructor(ctor)) {
                continue;
            }
            matching.add(ctor);
            if (Modifier.isPrivate(ctor.getModifiers()) && canonical == null) {
                canonical = ctor;
            }
        }
        List<Constructor<?>> toHook = new ArrayList<>();
        if (canonical != null) {
            toHook.add(canonical);
        } else {
            toHook.addAll(matching);
        }

        int installed = 0;
        for (Constructor<?> ctor : toHook) {
            try {
                module.hook(ctor)
                        .setExceptionMode(ExceptionMode.PROTECTIVE)
                        .intercept(chain -> {
                            if (!SpoofProps.spoofEnabled()) {
                                return chain.proceed();
                            }
                            List<Object> argsList = chain.getArgs();
                            if (argsList == null || argsList.size() <= 8) {
                                return chain.proceed();
                            }
                            String original = argsList.get(8) instanceof String
                                    ? (String) argsList.get(8) : null;
                            if (!nonEmpty(original)) {
                                return chain.proceed();
                            }
                            Integer slot = SpoofProps.currentThreadSlot();
                            String numeric = slot != null
                                    ? SpoofProps.spoofNetworkNumericForSlot(slot)
                                    : SpoofProps.spoofNumeric();
                            if (numeric == null) {
                                return chain.proceed();
                            }
                            Object[] args = argsList.toArray(new Object[0]);
                            args[8] = numeric;
                            return chain.proceed(args);
                        });
                installed++;
            } catch (Throwable t) {
                module.log(Log.ERROR, TAG,
                        "Failed to hook NetworkRegistrationInfo constructor", t);
            }
        }
        module.log(installed > 0 ? Log.INFO : Log.ERROR, TAG,
                "NetworkRegistrationInfo constructors hooked: " + installed
                        + " (deduplicated, canonical=" + (canonical != null) + ")");
    }
}
