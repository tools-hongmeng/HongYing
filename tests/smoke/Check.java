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
