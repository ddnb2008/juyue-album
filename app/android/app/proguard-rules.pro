# R8: google_mlkit_text_recognition 引用未打包的分语言识别器（app 只带 latin+chinese），
# 全量混淆模式下按缺类报错；仅反射路径引用、运行时不会触达 → dontwarn。
# 规则由 AGP 生成：build/app/outputs/mapping/release/missing_rules.txt
-dontwarn com.google.mlkit.vision.text.devanagari.**
-dontwarn com.google.mlkit.vision.text.japanese.**
-dontwarn com.google.mlkit.vision.text.korean.**

# 2026-11-14 release SP 全死根修：R8 混淆把 kotlin.coroutines.Continuation
# 改名（dex 实证 getAll(...Lra;)），jnigen 按原始名反射查找即 NoSuchMethodError
# （shared_preferences_android 2.5.0 未随包附带 consumer keep 规则）。全 App
# 不依赖混淆，直接关混淆=所有按名反射（jnigen/pigeon）链路安全。
-dontobfuscate

# release: verbose/debug/info logs never reach logcat (w/e kept for crash triage)
-assumenosideeffects class android.util.Log {
    public static int v(...);
    public static int d(...);
    public static int i(...);
}
