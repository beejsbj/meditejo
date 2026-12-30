#!/usr/bin/env bash
# Offline JVM trace for #211. Run with a JDK and kotlinc on PATH.
set -euo pipefail
cd "$(dirname "$0")"
src=../../../android/app/src/main/kotlin/meditofoundation/medito
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

# Compile the service's two gain paths verbatim in a small host. No Android SDK,
# Gradle, Flutter or device. A renamed or missing method must fail compilation.
sed -n -e '/^    private val fadeOutDurationMillis = /p' \
       -e '/^    private fun applyBackgroundSoundVolume(/,/^    }$/p' \
       -e '/^    private fun requestAudioFocus(/,/^    }$/p' \
       "$src/AudioPlayerService.kt" > "$work/methods"
sed "/^    \/\/ Service methods$/r $work/methods" TraceService.kt.in > "$work/TraceService.kt"

sources=("$src"/{CueMath,ExtendedTimeline,CueEngine,CueSoundBank}.kt
         "$work/TraceService.kt" fakes/*.kt CueGainTrace.kt)
if [[ -n "${KOTLIN_LIB_DIR:-}" ]]; then
    # Also support an offline directory of Kotlin compiler and runtime jars.
    java -cp "$KOTLIN_LIB_DIR/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
        -no-stdlib -no-reflect -classpath "$KOTLIN_LIB_DIR/kotlin-stdlib.jar" \
        "${sources[@]}" -d "$work/trace.jar"
    java -cp "$work/trace.jar:$KOTLIN_LIB_DIR/kotlin-stdlib.jar" meditofoundation.medito.CueGainTraceKt
else
    kotlinc "${sources[@]}" -include-runtime -d "$work/trace.jar"
    java -jar "$work/trace.jar"
fi
