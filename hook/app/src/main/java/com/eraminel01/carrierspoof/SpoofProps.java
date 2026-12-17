package com.eraminel01.carrierspoof;

import android.util.Log;

import java.lang.ref.ReferenceQueue;
import java.lang.ref.WeakReference;
import java.lang.reflect.Method;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Pattern;

import io.github.libxposed.api.XposedModule;

/**
 * Reads the per-SIM telephony properties written by the CarrierSpoof KernelSU
 * module. Values are comma separated lists indexed by SIM slot.
 *
 * <p>All spoofing is gated by {@link #ENABLED_FLAG}: the module publishes "1"
 * only while spoofing is enabled and applied (and "0" when disabled, restored
 * or uninstalled). An absent or non-"1" value means disabled, so the hook APK
 * behaves as a no-op when the module is not active.
 */
final class SpoofProps {
    static final String ENABLED_FLAG = "persist.sys.carrier_spoof.enabled";
    static final String NETWORK_ISO = "gsm.operator.iso-country";
    static final String NETWORK_NUMERIC = "gsm.operator.numeric";
    static final String NETWORK_ALPHA = "gsm.operator.alpha";
    static final String SIM_ISO = "gsm.sim.operator.iso-country";
    static final String SIM_NUMERIC = "gsm.sim.operator.numeric";
    static final String SIM_ALPHA = "gsm.sim.operator.alpha";
    static final String CARRIER_NAME_FLAG = "persist.sys.carrier_spoof.carrier_name";

    private static final Pattern ISO_PATTERN = Pattern.compile("^[a-z]{2}$");
    private static final Pattern NUMERIC_PATTERN = Pattern.compile("^\\d{5,6}$");
    // Must stay in sync with valid_alpha() in module/common.sh: 1-32 chars
    // from [A-Za-z0-9 ._+&()/-], no leading '-'.
    private static final Pattern ALPHA_PATTERN =
            Pattern.compile("^[A-Za-z0-9 ._+&()/\\-]{1,32}$");

    /**
     * How long a phoneId observed via Phone.getPhoneId() is used as a
     * best-effort slot hint for state objects that carry no slot id. A short
     * window keeps unrelated later work on the same thread from inheriting a
     * stale slot, while covering the synchronous call chain that constructs
     * ServiceState/CellIdentity/NetworkRegistrationInfo for that phone.
     */
    private static final long THREAD_SLOT_TTL_NANOS = 1_000_000_000L;

    private static final Object METHOD_LOCK = new Object();
    private static Method systemPropertiesGet;
    private static boolean methodResolved;

    private static volatile XposedModule moduleRef;
    private static volatile boolean loggedReflectionFailure;

    private static final ThreadLocal<Integer> SCOPED_SLOT = new ThreadLocal<>();
    private static final ThreadLocal<Integer> RECENT_PHONE_ID = new ThreadLocal<>();
    private static final ThreadLocal<Long> RECENT_PHONE_ID_TIME = new ThreadLocal<>();
    private static final WeakIdentityMap OBJECT_SLOTS = new WeakIdentityMap();

    private interface Validator {
        String validate(String value);
    }

    private static final Validator ISO_VALIDATOR = new Validator() {
        @Override
        public String validate(String value) {
            return validIso(value);
        }
    };

    private static final Validator NUMERIC_VALIDATOR = new Validator() {
        @Override
        public String validate(String value) {
            return validNumeric(value);
        }
    };

    private static final Validator ALPHA_VALIDATOR = new Validator() {
        @Override
        public String validate(String value) {
            return validAlpha(value);
        }
    };

    private SpoofProps() {
    }

    static void attachLogger(XposedModule module) {
        moduleRef = module;
    }

    private static Method resolveGetter() {
        Throwable failure = null;
        Method getter;
        synchronized (METHOD_LOCK) {
            if (!methodResolved) {
                methodResolved = true;
                try {
                    Class<?> systemProperties = Class.forName("android.os.SystemProperties");
                    Method resolved = systemProperties.getDeclaredMethod(
                            "get", String.class, String.class);
                    resolved.setAccessible(true);
                    systemPropertiesGet = resolved;
                } catch (Throwable t) {
                    systemPropertiesGet = null;
                    failure = t;
                }
            }
            getter = systemPropertiesGet;
        }
        if (failure != null) {
            logReflectionFailureOnce(failure);
        }
        return getter;
    }

    private static void logReflectionFailureOnce(Throwable failure) {
        if (loggedReflectionFailure) {
            return;
        }
        synchronized (SpoofProps.class) {
            if (loggedReflectionFailure) {
                return;
            }
            loggedReflectionFailure = true;
            String message = "android.os.SystemProperties.get reflection failed;"
                    + " carrier spoof properties unavailable";
            XposedModule module = moduleRef;
            if (module != null) {
                module.log(Log.ERROR, CarrierSpoofHook.TAG, message, failure);
            } else {
                Log.e(CarrierSpoofHook.TAG, message, failure);
            }
        }
    }

    static String getProp(String key, String defaultValue) {
        try {
            Method getter = resolveGetter();
            if (getter == null) {
                return defaultValue;
            }
            Object value = getter.invoke(null, key, defaultValue);
            return value instanceof String ? (String) value : defaultValue;
        } catch (Throwable ignored) {
            return defaultValue;
        }
    }

    /**
     * Master enable switch. Read directly from the property (the reflective
     * getter itself is cached) so disabling or uninstalling the module takes
     * effect immediately on the next hook invocation.
     */
    static boolean spoofEnabled() {
        return "1".equals(getProp(ENABLED_FLAG, "0"));
    }

    private static String[] partsOf(String prop) {
        String raw = getProp(prop, "");
        if (raw == null || raw.isEmpty()) {
            return new String[0];
        }
        return raw.split(",", -1);
    }

    private static String atSlot(String[] parts, int slot) {
        if (slot < 0 || parts == null || parts.length == 0) {
            return null;
        }
        // Early boot can expose a single-entry list ("310030") before the
        // second slot has been populated, with no comma to index by slot.
        // Treat that sole entry as applying to every slot so SIM2 hooks work;
        // multi-entry lists keep their explicit empty entries (no SIM).
        if (parts.length == 1 && slot > 0) {
            String only = parts[0].trim();
            return only.isEmpty() ? null : only;
        }
        if (slot >= parts.length) {
            return null;
        }
        String value = parts[slot].trim();
        return value.isEmpty() ? null : value;
    }

    static String atSlot(String prop, int slot) {
        if (slot < 0) {
            return null;
        }
        String raw = getProp(prop, "");
        if (raw == null || raw.isEmpty()) {
            return null;
        }
        return atSlot(raw.split(",", -1), slot);
    }

    private static String validIso(String value) {
        if (value == null) {
            return null;
        }
        String lower = value.toLowerCase(Locale.ROOT);
        return ISO_PATTERN.matcher(lower).matches() ? lower : null;
    }

    private static String validNumeric(String value) {
        if (value == null) {
            return null;
        }
        return NUMERIC_PATTERN.matcher(value).matches() ? value : null;
    }

    private static String validAlpha(String value) {
        if (value == null) {
            return null;
        }
        if (value.length() < 1 || value.length() > 32) {
            return null;
        }
        if (value.startsWith("-")) {
            return null;
        }
        return ALPHA_PATTERN.matcher(value).matches() ? value : null;
    }

    static String isoForSlot(String prop, int slot) {
        return validIso(atSlot(prop, slot));
    }

    static String numericForSlot(String prop, int slot) {
        return validNumeric(atSlot(prop, slot));
    }

    static String alphaForSlot(String prop, int slot) {
        return validAlpha(atSlot(prop, slot));
    }

    static boolean carrierNameSpoofEnabled() {
        return spoofEnabled() && "1".equals(getProp(CARRIER_NAME_FLAG, "0"));
    }

    /** SIM-facing per-slot numeric: SIM property preferred, then network. */
    static String spoofNumericForSlot(int slot) {
        if (!spoofEnabled() || slot < 0) {
            return null;
        }
        String value = numericForSlot(SIM_NUMERIC, slot);
        if (value == null) {
            value = numericForSlot(NETWORK_NUMERIC, slot);
        }
        return value;
    }

    /** SIM-facing per-slot ISO country: SIM property preferred, then network. */
    static String spoofIsoForSlot(int slot) {
        if (!spoofEnabled() || slot < 0) {
            return null;
        }
        String value = isoForSlot(SIM_ISO, slot);
        if (value == null) {
            value = isoForSlot(NETWORK_ISO, slot);
        }
        return value;
    }

    /** SIM-facing per-slot operator alpha: SIM property preferred, then network. */
    static String spoofAlphaForSlot(int slot) {
        if (!spoofEnabled() || slot < 0) {
            return null;
        }
        String value = alphaForSlot(SIM_ALPHA, slot);
        if (value == null) {
            value = alphaForSlot(NETWORK_ALPHA, slot);
        }
        return value;
    }

    /** Network-facing per-slot numeric: network property preferred, then SIM. */
    static String spoofNetworkNumericForSlot(int slot) {
        if (!spoofEnabled() || slot < 0) {
            return null;
        }
        String value = numericForSlot(NETWORK_NUMERIC, slot);
        if (value == null) {
            value = numericForSlot(SIM_NUMERIC, slot);
        }
        return value;
    }

    /** Network-facing per-slot alpha: network property preferred, then SIM. */
    static String spoofNetworkAlphaForSlot(int slot) {
        if (!spoofEnabled() || slot < 0) {
            return null;
        }
        String value = alphaForSlot(NETWORK_ALPHA, slot);
        if (value == null) {
            value = alphaForSlot(SIM_ALPHA, slot);
        }
        return value;
    }

    /**
     * Deterministic global selection for consumers without slot context:
     * use the lowest slot that has a usable value, preferring the network
     * property within that slot. The chosen slot does not jump to another SIM
     * when the two property lists briefly disagree during a module update.
     */
    private static String selectFirstConfigured(
            String[] preferredParts, String[] fallbackParts, Validator validator) {
        int slots = Math.max(preferredParts.length, fallbackParts.length);
        for (int slot = 0; slot < slots; slot++) {
            String preferred = validator.validate(atSlot(preferredParts, slot));
            if (preferred != null) {
                return preferred;
            }
            String fallback = validator.validate(atSlot(fallbackParts, slot));
            if (fallback != null) {
                return fallback;
            }
        }
        return null;
    }

    /**
     * Network-facing global numeric for consumers without slot/phone context
     * (CellIdentity/NetworkRegistrationInfo construction, MccTable). Prefers
     * gsm.operator.numeric, falls back to gsm.sim.operator.numeric, and picks
     * the lowest configured slot deterministically.
     */
    static String spoofNumeric() {
        if (!spoofEnabled()) {
            return null;
        }
        return selectFirstConfigured(
                partsOf(NETWORK_NUMERIC), partsOf(SIM_NUMERIC), NUMERIC_VALIDATOR);
    }

    /** Network-facing global alpha, same slot/property preference as spoofNumeric(). */
    static String spoofAlpha() {
        if (!spoofEnabled()) {
            return null;
        }
        return selectFirstConfigured(
                partsOf(NETWORK_ALPHA), partsOf(SIM_ALPHA), ALPHA_VALIDATOR);
    }

    /** Network-facing global ISO country, same slot/property preference as spoofNumeric(). */
    static String spoofIso() {
        if (!spoofEnabled()) {
            return null;
        }
        return selectFirstConfigured(
                partsOf(NETWORK_ISO), partsOf(SIM_ISO), ISO_VALIDATOR);
    }

    /**
     * ISO for PhoneInterfaceManager.getNetworkCountryIsoForPhone(int). The
     * argument is a phoneId, which normally equals the slot index for
     * PhoneFactory phones, but that mapping is not guaranteed for eSIM or
     * multi-slot configurations. -1 is treated as the default/first
     * configured phone. An explicitly empty in-range entry (no SIM) yields
     * null so the original value is returned.
     */
    static String spoofIsoForPhone(int phoneId) {
        if (!spoofEnabled() || phoneId < -1) {
            return null;
        }
        String[] netParts = partsOf(NETWORK_ISO);
        String[] simParts = partsOf(SIM_ISO);
        if (phoneId == -1) {
            return selectFirstConfigured(netParts, simParts, ISO_VALIDATOR);
        }
        String exact = validIso(atSlot(netParts, phoneId));
        if (exact == null) {
            exact = validIso(atSlot(simParts, phoneId));
        }
        if (exact != null) {
            return exact;
        }
        int configuredLength = Math.max(netParts.length, simParts.length);
        if (phoneId < configuredLength) {
            return null;
        }
        return selectFirstConfigured(netParts, simParts, ISO_VALIDATOR);
    }

    // ---- Slot context helpers for state objects without a slot id ----

    /**
     * Establish a known slot for the duration of a synchronous per-phone call
     * (e.g. Phone.getServiceState()). Restores any previously scoped slot so
     * nested hooks compose safely.
     */
    static Integer pushScopedSlot(int slot) {
        Integer previous = SCOPED_SLOT.get();
        if (slot >= 0) {
            SCOPED_SLOT.set(slot);
        } else {
            SCOPED_SLOT.remove();
        }
        return previous;
    }

    static void popScopedSlot(Integer previous) {
        if (previous == null) {
            SCOPED_SLOT.remove();
        } else {
            SCOPED_SLOT.set(previous);
        }
    }

    /** Best-effort hint recorded whenever a Phone reports its phoneId. */
    static void noteThreadPhoneId(int phoneId) {
        if (phoneId < 0) {
            RECENT_PHONE_ID.remove();
            RECENT_PHONE_ID_TIME.remove();
            return;
        }
        RECENT_PHONE_ID.set(phoneId);
        RECENT_PHONE_ID_TIME.set(System.nanoTime());
    }

    /** Current thread's slot context, or null if none is known/fresh. */
    static Integer currentThreadSlot() {
        Integer scoped = SCOPED_SLOT.get();
        if (scoped != null) {
            return scoped;
        }
        Integer recent = RECENT_PHONE_ID.get();
        if (recent == null) {
            return null;
        }
        Long recordedAt = RECENT_PHONE_ID_TIME.get();
        if (recordedAt == null
                || System.nanoTime() - recordedAt > THREAD_SLOT_TTL_NANOS) {
            RECENT_PHONE_ID.remove();
            RECENT_PHONE_ID_TIME.remove();
            return null;
        }
        return recent;
    }

    /** Map a state object (e.g. ServiceState) to the slot it belongs to. */
    static void recordObjectSlot(Object object, int slot) {
        if (object != null && slot >= 0) {
            OBJECT_SLOTS.put(object, slot);
        }
    }

    static Integer slotForObject(Object object) {
        if (object == null) {
            return null;
        }
        return OBJECT_SLOTS.get(object);
    }

    static String mccOf(String numeric) {
        if (numeric == null || numeric.length() < 5) {
            return null;
        }
        return numeric.substring(0, 3);
    }

    static String mncOf(String numeric) {
        if (numeric == null || numeric.length() < 5) {
            return null;
        }
        return numeric.substring(3);
    }

    /**
     * Small synchronized weak identity map. WeakHashMap cannot be used for
     * mutable state objects because their equals/hashCode compare field
     * contents that change over time.
     */
    private static final class WeakIdentityMap {
        private final ReferenceQueue<Object> queue = new ReferenceQueue<>();
        private final Map<Key, Integer> map = new HashMap<>();

        private static final class Key extends WeakReference<Object> {
            private final int hash;

            Key(Object referent, ReferenceQueue<Object> queue) {
                super(referent, queue);
                this.hash = System.identityHashCode(referent);
            }

            @Override
            public int hashCode() {
                return hash;
            }

            @Override
            public boolean equals(Object other) {
                if (this == other) {
                    return true;
                }
                if (!(other instanceof Key)) {
                    return false;
                }
                Object mine = get();
                Object theirs = ((Key) other).get();
                return mine != null && mine == theirs;
            }
        }

        synchronized void put(Object key, int value) {
            if (key == null) {
                return;
            }
            expunge();
            map.put(new Key(key, queue), value);
        }

        synchronized Integer get(Object key) {
            if (key == null) {
                return null;
            }
            expunge();
            return map.get(new Key(key, null));
        }

        private void expunge() {
            Object ref;
            while ((ref = queue.poll()) != null) {
                map.remove(ref);
            }
        }
    }
}
