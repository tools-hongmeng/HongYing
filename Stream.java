import com.huawei.hosscrcpy.api.*;
import java.io.*;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;

/** One typed, local pipe in each direction. No LAN control listener. */
public final class Stream {
    private static final FileOutputStream output = new FileOutputStream(FileDescriptor.out);
    private static final ByteBuffer chunk = ByteBuffer.allocate(128 * 1024);
    private static final int VIDEO = 1, PROGRESS = 2, FAILURE = 3, NOTE = 4;
    private final HosRemoteDevice phone;
    private final ScreenMonitor monitor;
    private final ExecutorService capture = Executors.newSingleThreadExecutor();
    private boolean streaming; // Touched only by the capture worker.
    private volatile ScreenMonitor.State state;
    private volatile Size verifiedSize;
    private final ExecutorService geometry = Executors.newSingleThreadExecutor();
    private final AtomicBoolean checkingSize = new AtomicBoolean();
    private volatile int epoch;
    // Control epochs change on every state transition. Capture survives a slow probe.
    // A zero capture epoch means there is no active or queued capture.
    private volatile int captureEpoch;
    private boolean checkingShown, awaitingVideo, retried;
    private long waitingSince;
    private static final int LOCKED = 6, RESUME = 7, CHECKING = 8, MARKET_NAME = 9;
    private final AtomicBoolean closing = new AtomicBoolean();
    // Only the pipe reader submits actions. Keep one slot for releasing a contact on overflow.
    private final ThreadPoolExecutor actions = new ThreadPoolExecutor(
        1,1,0,TimeUnit.MILLISECONDS,new ArrayBlockingQueue<>(257));
    private volatile boolean overloaded;
    private static final int BACK=3, HOME=4, RECENTS=10;
    private static final int DOWN=11, MOVE=12, UP=13, CANCEL=14;
    private static final long TOUCH_TIMEOUT = TimeUnit.SECONDS.toNanos(5);
    private final Object touchLock = new Object();
    private Gesture held;
    private volatile long lastTouch;
    private volatile long touchGeneration;
    // Only the pipe reader replaces this slot. The actions worker takes its value once.
    private AtomicReference<Gesture> pendingMove;
    private volatile boolean ready;
    private volatile long lastPacket = System.nanoTime();
    private volatile long lastCommand;
    private final AtomicBoolean checkingFrame = new AtomicBoolean();
    private final ScheduledExecutorService timer = Executors.newSingleThreadScheduledExecutor(r -> {
        Thread t = new Thread(r, "key-frame");
        t.setDaemon(true);
        return t;
    });
    private Stream(String address, String hdc, String server, int frameRate) {
        HosRemoteConfig config = new HosRemoteConfig(address);
        config.setIp("127.0.0.1");
        config.setHdcPath(hdc);
        config.setHdcPort(server);
        config.setScale(1);
        // Limit work at the encoder, preserving all H.264 references and full touch coordinates.
        int bitRate = switch (frameRate) {
            case 50 -> 16;
            case 120 -> 30;
            default -> throw new IllegalArgumentException("Invalid frame rate");
        };
        config.setFrameRate(frameRate);
        config.setBitRate(bitRate);
        config.setIFrameInterval(1000);
        phone = new HosRemoteDevice(config);
        monitor = new ScreenMonitor(address, hdc, server, this::screenChanged,
                text -> message(NOTE, text), name -> message(MARKET_NAME, name));
    }
    private static void packet(int type, byte[] data) {
        packet(type, ByteBuffer.wrap(data));
    }
    private static synchronized void packet(int type, ByteBuffer data) {
        // An interrupted SDK callback would close a shared FileChannel for every
        // writer. Use the blocking stream and hold the lock through the last chunk.
        chunk.clear().put((byte)type).putInt(data.remaining());
        try {
            do {
                int n = Math.min(data.remaining(), chunk.remaining());
                data.get(chunk.array(), chunk.position(), n);
                output.write(chunk.array(), 0, chunk.position() + n);
                chunk.clear();
            } while (data.hasRemaining());
        } catch (IOException closed) {
            // The controlling process also closes stdin and stops the capture.
        }
    }
    private static void message(int tag, String value) {
        packet(tag, value.getBytes(StandardCharsets.UTF_8));
    }
    private synchronized void screenChanged(ScreenMonitor.State next) {
        if (closing.get() || state==next) return;
        state=next;
        int current=++epoch;
        if (next==ScreenMonitor.State.LOCKED) {
            checkingShown=false;
            message(LOCKED, "等待系统确认解锁…");
            invalidateTouch();
            retireCapture();
            return;
        }
        if (next==ScreenMonitor.State.UNKNOWN) {
            // Stop forwarding input and frames now, even if startup is still in flight.
            // Preserve the encoder and its callbacks while the next status check runs.
            invalidateTouch();
            if (captureEpoch==0) showChecking(current);
            else {
                timer.schedule(() -> showChecking(current),1200,TimeUnit.MILLISECONDS);
                timer.schedule(() -> expireCapture(current),8,TimeUnit.SECONDS);
            }
            return;
        }
        if (captureEpoch==0 || checkingShown) {
            checkingShown=false;
            message(RESUME, "正在获取手机画面…");
            awaitingVideo=true;
            waitingSince=System.nanoTime();
        }
        if (captureEpoch==0) {
            retried=false;
            beginCapture(current);
        } else if (ready) {
            updateGeometry();
            timer.execute(this::requestFrame);
        }
    }
    private synchronized void showChecking(int current) {
        if (closing.get() || current!=epoch || state!=ScreenMonitor.State.UNKNOWN) return;
        checkingShown=true;
        message(CHECKING, "无线调试响应较慢，正在重新确认手机状态");
    }
    private synchronized void expireCapture(int current) {
        if (!closing.get() && current==epoch && state==ScreenMonitor.State.UNKNOWN) retireCapture();
    }
    private void retireCapture() {
        if (captureEpoch==0) return;
        captureEpoch=0;
        ready=false;
        verifiedSize=null;
        capture.execute(this::stopVideo);
    }
    private void beginCapture(int current) {
        captureEpoch=current;
        capture.execute(() -> startVideo(current));
    }
    private void startVideo(int current) {
        if (current!=captureEpoch || closing.get()) return;
        try {
            streaming=true;
            phone.startCaptureScreen(new ScreenCapCallback() {
                public void onReady() { captureReady(current); }
                public void onData(ByteBuffer bytes) { video(current, bytes); }
                public void onException(Throwable e) { interrupted(current, e); }
            });
        } catch (RuntimeException failed) { interrupted(current,failed); }
    }
    private void stopVideo() {
        if (!streaming) return;
        streaming=false;
        try { phone.stopCaptureScreen(); } catch (RuntimeException ignored) {}
    }
    private boolean unlocked() {
        return !closing.get() && state==ScreenMonitor.State.UNLOCKED && monitor.isUnlocked();
    }
    private synchronized void refreshGeometry() {
        verifiedSize=null;
        invalidateTouch();
        updateGeometry();
    }
    // Query the physical dimensions off the gesture path. Never delay a tap behind this shell call.
    private void updateGeometry() {
        if (closing.get() || !ready || !unlocked() || !checkingSize.compareAndSet(false,true)) return;
        int current=epoch;
        long generation=touchGeneration;
        geometry.execute(() -> {
            try {
                Size actual=phone.getScreenSize(true);
                synchronized (this) {
                    if (current==epoch && generation==touchGeneration && unlocked()) {
                        Size before=verifiedSize;
                        verifiedSize=actual;
                        if (before!=null && (actual==null || before.width!=actual.width || before.height!=actual.height))
                            invalidateTouch();
                    }
                }
            } catch (RuntimeException ignored) {
                message(NOTE,"无法确认屏幕尺寸，请稍后再试");
            } finally {
                checkingSize.set(false);
                // A resize during the query must not publish the old size or lose the new request.
                if (current!=epoch || generation!=touchGeneration) updateGeometry();
            }
        });
    }
    private synchronized void captureReady(int current) {
        if (closing.get() || current!=captureEpoch) return;
        ready = true;
        waitingSince=System.nanoTime();
        if (!unlocked()) return;
        updateGeometry();
        message(PROGRESS, "正在接收视频首帧…");
        timer.execute(this::requestFrame);
    }
    private void checkVideo() {
        synchronized (this) {
            if (!ready || !unlocked()) return;
            long now=System.nanoTime();
            // A ready callback alone does not prove the restarted encoder is sending.
            // Retry once, never interrupt a quiet stream that already sent a picture.
            if (awaitingVideo && !retried && now-waitingSince>=TimeUnit.SECONDS.toNanos(6)) {
                retried=true;
                message(PROGRESS, "尚未收到首帧，正在重新建立视频通道…");
                retireCapture();
                invalidateTouch();
                beginCapture(++epoch);
                return;
            }
            if (now-lastPacket<=TimeUnit.SECONDS.toNanos(2)) return;
        }
        requestFrame();
    }
    private void requestFrame() {
        if (ready && unlocked()) {
            try { phone.requestIDRFrame(); } catch (RuntimeException ignored) {}
        }
    }
    // A burst of commands needs at most one outstanding refresh check.
    private void refreshAfterCommand(int acceptedEpoch) {
        lastCommand=System.nanoTime();
        if (closing.get() || !checkingFrame.compareAndSet(false,true)) return;
        timer.schedule(() -> {
            checkingFrame.set(false);
            if (acceptedEpoch==epoch && lastPacket<lastCommand) requestFrame();
        },125,TimeUnit.MILLISECONDS);
    }
    private synchronized void video(int current, ByteBuffer bytes) {
        if (current!=captureEpoch || !unlocked() || !bytes.hasRemaining() || bytes.remaining() > 16*1024*1024) return;
        lastPacket = System.nanoTime();
        awaitingVideo=false;
        retried=false;
        packet(VIDEO, bytes.duplicate());
    }
    private synchronized void interrupted(int current, Throwable reason) {
        if (current==captureEpoch && !closing.get()) {
            ready=false;
            invalidateTouch();
            message(FAILURE, "手机投屏服务中断，请检查无线连接（" + reason.getClass().getSimpleName() + "）");
        }
    }
    private void close() {
        if (closing.compareAndSet(false, true)) {
            actions.shutdownNow();
            invalidateTouch();
            monitor.close();
            timer.shutdownNow();
            geometry.shutdownNow();
            try { actions.awaitTermination(350, TimeUnit.MILLISECONDS); }
            catch (InterruptedException interrupted) { Thread.currentThread().interrupt(); }
            capture.execute(this::stopVideo);
            capture.shutdown();
            try { capture.awaitTermination(3,TimeUnit.SECONDS); }
            catch (InterruptedException interrupted) { Thread.currentThread().interrupt(); }
        }
    }
    record Pixel(int x, int y) {
        boolean inside(int width, int height) { return x>=0 && y>=0 && x<width && y<height; }
    }
    record Gesture(int width, int height, Pixel point) {
        static Gesture read(byte[] data) {
            ByteBuffer buffer=ByteBuffer.wrap(data);
            int w=buffer.getInt(), h=buffer.getInt();
            return new Gesture(w,h,new Pixel(buffer.getInt(),buffer.getInt()));
        }
        boolean valid() {
            return width<=8192 && height<=8192 && point.inside(width,height);
        }
    }
    // The SDK has no cancel primitive. Complete a cancelled contact at its last valid point.
    private void releaseTouch() {
        synchronized (touchLock) {
            if (held==null) return;
            Pixel p=held.point;
            held=null;
            try { phone.onTouchUp(p.x,p.y); }
            catch (RuntimeException failed) { message(NOTE,"手机未确认抬起，请检查当前页面"); }
        }
    }
    private void invalidateTouch() {
        synchronized (touchLock) {
            touchGeneration++;
            releaseTouch();
        }
    }
    private void checkTouch() {
        // Do not block key-frame requests behind a healthy, in-flight SDK move.
        if (unlocked() && System.nanoTime()-lastTouch<TOUCH_TIMEOUT) return;
        synchronized (touchLock) {
            if (held!=null && (!unlocked() || System.nanoTime()-lastTouch>=TOUCH_TIMEOUT)) invalidateTouch();
        }
    }
    private void touch(int type, Gesture g, long generation) {
        synchronized (touchLock) {
            if (generation!=touchGeneration || overloaded) return;
            if (!ready || !unlocked() || !g.valid()) {
                releaseTouch();
                return;
            }
            if (type==DOWN) releaseTouch();
            else if (held==null) return;
            Size actual=verifiedSize;
            if (actual==null || actual.width!=g.width || actual.height!=g.height
                    || (held!=null && (held.width!=g.width || held.height!=g.height))) {
                releaseTouch();
                updateGeometry();
                message(NOTE, "正在确认屏幕尺寸，请稍后再点");
                return;
            }
            lastTouch=System.nanoTime();
            Pixel p=g.point;
            try {
                switch (type) {
                    case DOWN -> { held=g; phone.onTouchDown(p.x,p.y); }
                    case MOVE -> { phone.onTouchMove(p.x,p.y); held=g; }
                    case UP -> { held=g; releaseTouch(); }
                    default -> throw new IllegalArgumentException();
                }
            } catch (RuntimeException failed) {
                releaseTouch();
                message(NOTE,"手机未确认触控，请检查当前页面");
            }
        }
    }
    private void enqueueTouch(int type, byte[] payload, long generation) {
        if (type==CANCEL || payload.length!=16) {
            actions.execute(this::releaseTouch);
            return;
        }
        Gesture g=Gesture.read(payload);
        if (type!=MOVE) {
            actions.execute(() -> touch(type,g,generation));
            return;
        }
        // Keep only the newest adjacent Move while the SDK is busy. Never fold across Up or Down.
        if (pendingMove!=null) {
            Gesture before=pendingMove.get();
            if (before!=null && before.width==g.width && before.height==g.height && g.valid()
                    && before.valid() && pendingMove.compareAndSet(before,g)) return;
        }
        var slot=new AtomicReference<>(g);
        pendingMove=slot;
        actions.execute(() -> touch(MOVE,slot.getAndSet(null),generation));
    }
    static boolean validText(String text) {
        if (text.isBlank() || text.getBytes(StandardCharsets.UTF_8).length>1200) return false;
        return text.codePoints().allMatch(c -> Character.isLetterOrDigit(c)
            || " .,!?-_/@:()+=，。！、？：；（）【】《》“”‘’…".indexOf(c)>=0);
    }
    private void openRecents(int acceptedEpoch) throws InterruptedException {
        // A queued command can outlive a rotation. Use the dimensions at execution.
        Size size=verifiedSize;
        if (size==null) {
            updateGeometry();
            try {
                size=geometry.submit(() -> verifiedSize).get(1,TimeUnit.SECONDS);
            } catch (ExecutionException | TimeoutException unavailable) {
                size=null;
            }
        }
        if (acceptedEpoch!=epoch || !ready || !unlocked() || overloaded) return;
        if (size==null || size!=verifiedSize || size.width<2 || size.height<8
                || size.width>8192 || size.height>8192) {
            message(NOTE,"无法确认屏幕尺寸，请稍后再试");
            return;
        }
        // Scale the verified bottom-edge gesture. The phone performs the hold locally.
        int x=size.width/2, start=size.height-2, end=(int)Math.round(size.height*1410.0/2232);
        String command="uinput -T -m "+x+" "+start+" "+x+" "+end+" -k 450 220";
        String reply=phone.executeShellCommand(command,5);
        String coordinates="startX:"+x+", startY:"+start+", endX:"+x+", endY:"+end;
        if (acceptedEpoch==epoch && (reply==null || reply.lines().noneMatch(coordinates::equals)))
            message(NOTE,"手机未确认最近任务手势，请核对画面");
    }
    private void command(int code, byte[] data, long generation, int acceptedEpoch) throws InterruptedException {
        releaseTouch();
        if (!ready || !unlocked()) return;
        switch (code) {
            case 1 -> {
                if (data.length!=16) return;
                touch(DOWN,Gesture.read(data),generation);
                try { Thread.sleep(45); } finally { releaseTouch(); }
            }
            case RECENTS -> {
                if (data.length==0) openRecents(acceptedEpoch);
            }
            case BACK,HOME -> {
                String key=code==BACK ? "Back" : "Home";
                if (data.length!=0) return;
                String reply=phone.executeShellCommand("uitest uiInput keyEvent "+key,5);
                if (reply==null || !reply.contains("No Error"))
                    message(NOTE,"手机未确认导航按键，请核对画面");
            }
            case 5 -> {
                String text = new String(data,StandardCharsets.UTF_8);
                if (!validText(text)) {
                    message(NOTE,"请输入单行中英文、数字或常用标点，最多 1200 字节");
                    return;
                }
                String result=phone.executeShellCommand("uitest uiInput text '"+text+"'",10);
                message(NOTE,result!=null && result.contains("No Error") ? "已提交文字，请在手机输入框核对" : "手机没有确认文字输入，请检查焦点");
            }
            default -> throw new IllegalArgumentException();
        }
    }
    private void run() throws Exception {
        DataInputStream input=new DataInputStream(new BufferedInputStream(System.in));
        message(PROGRESS,"正在检查手机状态…");
        monitor.start();
        timer.scheduleWithFixedDelay(this::checkTouch,100,100,TimeUnit.MILLISECONDS);
        timer.scheduleWithFixedDelay(this::checkVideo,2,2,TimeUnit.SECONDS);
        while (!closing.get()) {
            int type=input.read();
            if (type<0) break;
            int n=input.readInt();
            if (n<0 || n>4096) break;
            byte[] payload=new byte[n];
            input.readFully(payload);
            if (type!=MOVE || n!=16) pendingMove=null;
            if (type == 8 && n==0) { monitor.wake(); continue; }
            if (type == 9 && n==0) { refreshGeometry(); continue; }
            if (type == 6 && n==0) { timer.execute(this::requestFrame); continue; }
            int acceptedEpoch=epoch;
            long generation=touchGeneration;
            boolean gesture=type>=DOWN && type<=CANCEL;
            if (!ready || !unlocked()) {
                if (!gesture) packet(5,new byte[]{(byte)type});
                continue;
            }
            if (overloaded) continue;
            if (actions.getQueue().remainingCapacity()<=1) {
                // Do not block the reader or play back a flood after an SDK stall.
                // The worker skips the backlog and releases before accepting new inputs.
                overloaded=true;
                pendingMove=null;
                actions.execute(() -> {
                    releaseTouch();
                    overloaded=false;
                    message(NOTE,"操作积压过多，已清空队列，请重试");
                });
                continue;
            }
            if (gesture) {
                enqueueTouch(type,payload,generation);
                continue;
            }
            actions.execute(() -> {
                if (overloaded) return;
                // Navigation survives a resize, but no action crosses a lock or unlock.
                boolean navigation=type==BACK || type==HOME || type==RECENTS;
                boolean current=acceptedEpoch==epoch && (navigation || generation==touchGeneration);
                try {
                    if (current) command(type,payload,generation,acceptedEpoch);
                }
                catch (InterruptedException cancelled) { Thread.currentThread().interrupt(); }
                catch (RuntimeException error) { message(NOTE, "手机未确认操作，请检查当前页面"); }
                finally {
                    packet(5,new byte[]{(byte)type});
                    if (current) refreshAfterCommand(acceptedEpoch);
                }
            });
        }
    }
    public static void main(String[] args) {
        // Keep SDK diagnostics and binary frame data on separate channels.
        System.setOut(new PrintStream(OutputStream.nullOutputStream()));
        System.setErr(new PrintStream(OutputStream.nullOutputStream()));
        Stream stream=null;
        int rc=0;
        try {
            stream=new Stream(args[0],args[1],args[2],Integer.parseInt(args[3]));
            Runtime.getRuntime().addShutdownHook(new Thread(stream::close));
            stream.run();
        } catch (Throwable error) {
            message(FAILURE,"视频服务未能启动（"+error.getClass().getSimpleName()+"）");
            rc=1;
        } finally { if (stream!=null) stream.close(); }
        System.exit(rc);
    }
}
