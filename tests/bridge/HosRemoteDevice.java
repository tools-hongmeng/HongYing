package com.huawei.hosscrcpy.api;
import java.nio.*;
import java.nio.file.*;
import java.util.concurrent.*;
import java.io.IOException;
public class HosRemoteDevice {
    private static final CopyOnWriteArrayList<ScreenCapCallback> streams = new CopyOnWriteArrayList<>();
    private volatile ScreenCapCallback current;
    static {
        ScheduledExecutorService worker = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t=new Thread(r,"delayed-callback"); t.setDaemon(true); return t;
        });
        worker.scheduleWithFixedDelay(() -> {
            try {
                int count=streams.size();
                if (Files.deleteIfExists(Path.of("poke"))) {
                    if (count>0) signal(streams.get(count-1),(byte)0x41);
                    log(count>0?"PUSH":"NO_CAPTURE");
                }
                if (Files.deleteIfExists(Path.of("burst"))) {
                    var cb=streams.get(count-1);
                    // The reader signals again after the first header, with the
                    // payload still blocked in the pipe. Interrupt this callback.
                    Thread writer=Thread.currentThread();
                    new Thread(() -> {
                        try {
                            long deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(3);
                            while (!Files.deleteIfExists(Path.of("burst"))) {
                                if (System.nanoTime()>=deadline) throw new AssertionError("missing reader signal");
                                Thread.sleep(2);
                            }
                            writer.interrupt();
                            log("INTERRUPTED");
                        } catch (IOException | InterruptedException e) { throw new AssertionError(e); }
                    }, "interrupt-writer").start();
                    frame(cb, true, 2*1024*1024+13);
                    if (!Thread.interrupted()) throw new AssertionError("write lost interrupt");
                    writer.interrupt();
                    frame(cb, false, 7);
                    if (!Thread.interrupted()) throw new AssertionError("preexisting interrupt lost");
                    frame(cb, false, 1024*1024+29);
                    frame(cb, true, 3);
                    log("BURST");
                }
                if (Files.deleteIfExists(Path.of("late"))) {
                    var stale=streams.get(0);
                    stale.onReady();
                    signal(stale,(byte)0x65);
                    stale.onException(new IllegalStateException("obsolete"));
                    log("LATE");
                }
            } catch (IOException e) { throw new IllegalStateException(e); }
        },0,10,TimeUnit.MILLISECONDS);
    }
    public HosRemoteDevice(HosRemoteConfig config) {}
    private static synchronized void log(String event) {
        try { Files.writeString(Path.of("calls"),event+"\n",StandardOpenOption.CREATE,StandardOpenOption.APPEND); }
        catch (IOException e) { throw new IllegalStateException(e); }
    }
    public void startCaptureScreen(ScreenCapCallback callback) {
        if (current!=null || streams.contains(callback)) throw new AssertionError("reused callback");
        current=callback;
        streams.add(callback);
        log("START "+streams.size());
        callback.onReady();
    }
    // Intentionally not decodable: just transport markers with position, limit and generation.
    private static void signal(ScreenCapCallback cb, byte type) {
        ByteBuffer b=ByteBuffer.allocateDirect(12);
        b.put(new byte[]{99,0,0,0,1,type,(byte)(42+streams.indexOf(cb)),98}).flip().position(1).limit(7);
        cb.onData(b);
        if (b.position()!=1 || b.limit()!=7) throw new AssertionError();
    }
    private static void frame(ScreenCapCallback cb, boolean direct, int n) {
        ByteBuffer storage=direct ? ByteBuffer.allocateDirect(n+17) : ByteBuffer.allocate(n+17);
        ByteBuffer b=storage.position(4).slice().position(7).limit(n+7);
        for (int i=0; i<n; i++) b.put(i+7,(byte)i);
        if (direct) b=b.asReadOnlyBuffer();
        b.mark();
        cb.onData(b);
        if (b.position()!=7 || b.limit()!=n+7) throw new AssertionError("changed buffer bounds");
        b.reset(); // The callback must also preserve the SDK's mark.
    }
    public void requestIDRFrame() {
        var cb=current;
        if(cb==null) throw new AssertionError("no active stream");
        log("IDR");
        if (!Files.exists(Path.of("pause-idr"))) signal(cb,(byte)0x65);
    }
    public void stopCaptureScreen() {
        var cb=current;
        current=null;
        log("STOP "+(streams.indexOf(cb)+1));
    }
    public Size getScreenSize(boolean fresh) {
        boolean landscape=Files.exists(Path.of("landscape"));
        log("SIZE");
        return landscape ? new Size(2232,1320) : new Size(1320,2232);
    }
    public void onTouchDown(int x,int y) {log("DOWN "+x+" "+y);}
    public void onTouchUp(int x,int y) {log("UP "+x+" "+y);}
    private void pauseIfRequested(String name) {
        if (Files.exists(Path.of(name))) {
            log("WAIT");
            long deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(2);
            while (Files.exists(Path.of(name)) && System.nanoTime()<deadline) {
                try { Thread.sleep(2); }
                catch (InterruptedException e) { Thread.currentThread().interrupt(); break; }
            }
        }
    }
    public void onTouchMove(int x,int y) {
        pauseIfRequested("stall");
        if (Files.exists(Path.of("fail-move"))) throw new IllegalStateException("simulated");
        log("MOVE "+x+" "+y);
    }
    public String executeShellCommand(String command,int timeout) {
        pauseIfRequested("stall-key");
        log("COMMAND "+command);
        if (!command.startsWith("uinput ")) return "No Error";
        String coordinates=switch (command) {
            case "uinput -T -m 660 2230 660 1410 -k 450 220" -> "startX:660, startY:2230, endX:660, endY:1410";
            case "uinput -T -m 1116 1318 1116 834 -k 450 220" -> "startX:1116, startY:1318, endX:1116, endY:834";
            default -> throw new AssertionError(command);
        };
        if (Files.exists(Path.of("wrong-coordinates"))) coordinates="startX:660, startY:2230, endX:660, endY:1409";
        return coordinates+"\nfingerCount:1\nkeepTimeMs:450\nsmoothTimeMs:220\n"
            +"If the command does not work as expected, check whether the specified coordinates exceed the screen boundary\n";
    }
}
