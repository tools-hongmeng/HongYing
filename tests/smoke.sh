#!/bin/zsh
# Verify a moved app without starting the UI, HDC or a phone session.
set -euo pipefail
umask 077
unset CLASSPATH JAVA_TOOL_OPTIONS JDK_JAVA_OPTIONS _JAVA_OPTIONS
app="${1:?请传入待检查的 鸿映.app 路径}"
app="${app:A}"
cd "${0:A:h:h}"
codesign --verify --deep --strict "$app"
python3 -B tests/audit.py app "$app"
res="$app/Contents/Resources"
runtime="$res/runtime"
[[ -x "$app/Contents/MacOS/HongYing" && -x "$app/Contents/MacOS/MirrorCore" && -x "$runtime/hdc" && -f "$runtime/libusb_shared.dylib" ]]
for binary in "$app/Contents/MacOS"/{HongYing,MirrorCore} "$runtime"/{hdc,libusb_shared.dylib,jre/bin/java,jre/lib/server/libjvm.dylib}; do
    lipo "$binary" -verify_arch arm64
done
codesign --verify --strict "$runtime/hdc"
codesign --verify --strict "$runtime/libusb_shared.dylib"
mkdir -p .build
tmp=$(mktemp -d "$PWD/.build/smoke-XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cat > "$tmp/Check.java" <<'JAVA'
import java.nio.file.Path;
import java.util.concurrent.TimeUnit;
class Check {
    public static void main(String[] args) throws Exception {
        String[] classes = {
            "Stream", "ScreenMonitor", "com.huawei.hosscrcpy.api.HosRemoteConfig",
            "com.huawei.hosscrcpy.api.HosRemoteDevice", "com.huawei.hosscrcpy.api.Size",
            "com.huawei.hosscrcpy.api.ScreenCapCallback", "io.grpc.netty.NettyChannelProvider",
            "io.grpc.internal.DnsNameResolverProvider", "io.netty.channel.nio.NioEventLoopGroup"
        };
        for (String name : classes) Class.forName(name, false, Check.class.getClassLoader());
        Path java = Path.of(System.getProperty("java.home"), "bin", "java");
        var child = new ProcessBuilder(java.toString(), "-XX:-UsePerfData", "-version")
            .redirectError(ProcessBuilder.Redirect.DISCARD).start();
        try {
            if (!child.waitFor(6, TimeUnit.SECONDS) || child.exitValue()!=0)
                throw new AssertionError("embedded Java subprocess failed");
        } finally { child.destroyForcibly(); }
        System.out.println("PASS embedded Java, subprocess and " + classes.length + " classes");
    }
}
JAVA
jdk=$(/usr/libexec/java_home -F -v 17 -a arm64)
"$jdk/bin/javac" -proc:none --release 17 -d "$tmp" "$tmp/Check.java"
"$runtime/jre/bin/java" -XX:-UsePerfData -Xverify:all -cp "$tmp:$res/classes:$runtime/hosScrcpy-1.0.18-beta.jar" Check
