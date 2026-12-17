-dontwarn io.github.libxposed.annotation.**
-adaptresourcefilecontents META-INF/xposed/java_init.list

# Keep the entry point and all hook classes under their original names so the
# xposed metadata and reflected target strings stay intact after R8.
-keep class com.eraminel01.carrierspoof.** { *; }
-keep,allowoptimization,allowobfuscation public class * extends io.github.libxposed.api.XposedModule {
    public <init>();
}
