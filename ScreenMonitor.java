import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.*;
import java.util.function.Consumer;
import java.util.regex.Pattern;

/** Independent lock and power probes for one already-authorized HDC target. */
final class ScreenMonitor implements AutoCloseable {
    enum State { UNKNOWN, LOCKED, UNLOCKED }
    private enum Power { ON, OFF, UNKNOWN }
    private record Sample(State state, long confirmed) {
        long remaining() { return FRESH_NS - (System.nanoTime() - confirmed); }
    }

    private static final Pattern LOCK = Pattern.compile(
        "(?m)^\\h*\\*\\h+screenLocked\\h+(true|false)\\h+[0-9]+\\h*$");
    private static final Pattern POWER = Pattern.compile(
        "(?m)^Current State:\\h+(\\w+)\\h+Reason:\\h+\\S+\\h+Time:\\h+[0-9]+\\h*$");
    private static final Pattern MARKET_NAME = Pattern.compile(
        " *([\\p{L}\\p{N}][\\p{L}\\p{N} .+()\\-]*)(?:\\r?\\n)?");
    private static final int TIMEOUT_MS = 4000, WAKE_TIMEOUT_MS = 750, MAX_BYTES = 32768;
    private static final long FRESH_NS = TimeUnit.MILLISECONDS.toNanos(1250);
    private final String address, hdc, endpoint;
    private final Consumer<State> onState;
    private final Consumer<String> notice, onMarketName;
    private static final ThreadFactory THREADS = r -> {
        Thread t = new Thread(r, "screen-monitor");
        t.setDaemon(true);
        return t;
    };
    // Never queue expiry behind either probe or an independent wake command.
    private final ScheduledExecutorService coordinator = Executors.newSingleThreadScheduledExecutor(THREADS);
    // Both probes and wake remain independent while the one-off name query runs.
    private final ExecutorService workers = Executors.newFixedThreadPool(4, THREADS);
    private volatile Sample latest;
    private volatile boolean pendingSleep;
    private boolean started, wokeThisCycle;
    private long nextWake;

    ScreenMonitor(String address, String hdc, String server,
                  Consumer<State> onState, Consumer<String> notice, Consumer<String> onMarketName) {
        this.address = address;
        this.hdc = hdc;
        this.endpoint = "127.0.0.1:" + server;
        this.onState = onState;
        this.notice = notice;
        this.onMarketName = onMarketName;
        nextWake = System.nanoTime();
    }

    synchronized void start() {
        if (started || coordinator.isShutdown()) return;
        started = true;
        coordinator.execute(this::poll);
        workers.execute(() -> {
            try {
                String name = marketName(run(1000, "param", "get", "const.product.name"));
                if (!workers.isShutdown() && !name.isEmpty()) onMarketName.accept(name);
            } catch (InterruptedException cancelled) {
                Thread.currentThread().interrupt();
            }
        });
    }

    // A single-key param get prints the value followed by a space and newline.
    // Its failure diagnostic can also exit successfully. Never display raw output.
    static String marketName(String reply) {
        var match = MARKET_NAME.matcher(reply);
        if (!match.matches()) return "";
        String name = match.group(1).stripTrailing();
        if (name.getBytes(StandardCharsets.UTF_8).length > 96 || name.codePoints().noneMatch(Character::isLetter))
            return "";
        return switch (name.toLowerCase(Locale.ROOT)) {
            case "unknown", "default", "null", "none", "undefined", "n.a.", "not available",
                 "error", "failed", "permission denied", "not found", "未知", "未知设备" -> "";
            default -> name;
        };
    }

    boolean isUnlocked() {
        Sample s = latest;
        return !coordinator.isShutdown() && !pendingSleep && s != null && s.state == State.UNLOCKED && s.remaining()>0;
    }

    private static String single(Pattern pattern, String text) {
        var match = pattern.matcher(text);
        if (!match.find()) return "";
        String value = match.group(1);
        return match.find() ? "" : value; // Cannot select an active user from multiple rows.
    }

    private synchronized void poll() {
        if (coordinator.isShutdown()) return;
        Poll round = new Poll();
        workers.execute(() -> round.query(true));
        workers.execute(() -> round.query(false));
    }

    // A round owns exactly one pair. Only the coordinator combines the replies.
    private final class Poll {
        private final long startedAt = System.nanoTime();
        private State lock;
        private Power power;

        void query(boolean lockProbe) {
            try {
                String text = lockProbe ? run(TIMEOUT_MS,"hidumper","-s","3704","-a","-all")
                                        : run(TIMEOUT_MS,"hidumper","-s","3301","-a","-s");
                long received = System.nanoTime();
                coordinator.execute(() -> accept(lockProbe, text, received));
            } catch (InterruptedException cancelled) {
                Thread.currentThread().interrupt();
            } catch (RejectedExecutionException closed) { /* monitor closed */ }
        }

        private void accept(boolean lockProbe, String text, long received) {
            if (lockProbe) {
                lock = switch (single(LOCK,text)) {
                    case "true" -> State.LOCKED;
                    case "false" -> State.UNLOCKED;
                    default -> State.UNKNOWN;
                };
            } else {
                power = switch (single(POWER,text)) {
                    case "AWAKE", "DIM" -> Power.ON;
                    case "INACTIVE", "SLEEP" -> Power.OFF;
                    default -> Power.UNKNOWN;
                };
            }
            if (lock == null || power == null) {
                // A positive lock is decisive. A negative power result also
                // closes the input gate without guessing the other reply.
                if (lock == State.LOCKED) publish(State.LOCKED, received);
                else if (power == Power.OFF) pendingSleep = true;
                else if (lock == State.UNKNOWN || power == Power.UNKNOWN) {
                    if (isUnlocked()) publish(State.UNKNOWN, received);
                }
                return;
            }
            State state = lock;
            if (lock == State.UNLOCKED && power != Power.ON)
                state = power == Power.OFF ? State.LOCKED : State.UNKNOWN;
            // HDC can buffer both replies. A late pair must not re-enable
            // controls after the user locked the phone during this poll.
            publish(state, state == State.UNLOCKED ? startedAt : received);
            synchronized (ScreenMonitor.this) {
                if (coordinator.isShutdown()) return;
                if (state == State.LOCKED && power == Power.OFF && !wokeThisCycle) sendWake();
                long elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startedAt);
                long delay = (isUnlocked() ? 450 : 200) - elapsed;
                coordinator.schedule(ScreenMonitor.this::poll, Math.max(40, delay), TimeUnit.MILLISECONDS);
            }
        }
    }

    // Publish expiry even while the next HDC pair is still pending. This
    // invalidates queued input before any later pair can reopen the gate.
    private void publish(State state, long confirmed) {
        if (coordinator.isShutdown()) return;
        Sample before = latest;
        if (state == State.UNLOCKED && before != null && before.state == State.UNLOCKED && before.remaining()<=0) {
            publish(State.UNKNOWN, System.nanoTime());
            before = latest;
        }
        Sample next = new Sample(state, confirmed);
        long remaining = next.remaining();
        if (state == State.UNLOCKED && remaining<=0) {
            publish(State.UNKNOWN, System.nanoTime());
            return;
        }
        synchronized (this) {
            if (coordinator.isShutdown()) return;
            latest = next;
            pendingSleep = false;
            if (state == State.UNLOCKED) {
                wokeThisCycle = false;
                coordinator.schedule(() -> {
                    if (latest == next) publish(State.UNKNOWN, System.nanoTime());
                }, remaining, TimeUnit.NANOSECONDS);
            }
        }
        if (before == null || before.state != state) onState.accept(state);
    }

    synchronized void wake() {
        if (!started || coordinator.isShutdown() || System.nanoTime() - nextWake < 0) return;
        sendWake();
    }

    private void sendWake() {
        wokeThisCycle = true; // Only a confirmed unlock starts a fresh cycle.
        nextWake = System.nanoTime() + TimeUnit.SECONDS.toNanos(1);
        workers.execute(() -> {
            try {
                String reply = run(WAKE_TIMEOUT_MS,"power-shell", "wakeup");
                if (!workers.isShutdown() && reply.lines().noneMatch("WakeupDevice is called"::equals))
                    notice.accept("手机未确认唤醒请求，请在手机上点亮屏幕");
            } catch (InterruptedException cancelled) {
                Thread.currentThread().interrupt();
            }
        });
    }

    private String run(int timeout, String... args) throws InterruptedException {
        if (workers.isShutdown()) return "";
        var builder = new ProcessBuilder(hdc, "-p", "-s", endpoint, "-t", address, "shell");
        builder.command().addAll(List.of(args));
        builder.redirectError(ProcessBuilder.Redirect.DISCARD);
        try {
            Process child = builder.start();
            try (var stdout = child.getInputStream()) {
                child.getOutputStream().close();
                // A legal report can exceed pipe capacity. Drain as the process
                // runs, without ever blocking on EOF or accepting a prefix.
                long deadline = System.nanoTime()+TimeUnit.MILLISECONDS.toNanos(timeout);
                byte[] bytes = new byte[MAX_BYTES+1];
                int used=0;
                boolean exited=false;
                while (true) {
                    long left = deadline-System.nanoTime();
                    if (left<=0) return "";
                    int available=stdout.available();
                    if (available>0) {
                        int n=stdout.read(bytes,used,Math.min(available,bytes.length-used));
                        if (n<=0 || (used+=n)>MAX_BYTES) return "";
                    } else if (exited) {
                        return child.exitValue()==0 ? new String(bytes,0,used,StandardCharsets.UTF_8) : "";
                    } else {
                        exited=child.waitFor(Math.min(left,TimeUnit.MILLISECONDS.toNanos(10)),TimeUnit.NANOSECONDS);
                    }
                }
            } finally {
                if (child.isAlive()) child.destroyForcibly().waitFor(200, TimeUnit.MILLISECONDS);
            }
        } catch (IOException unavailable) {
            return "";
        }
    }

    @Override public void close() {
        synchronized (this) {
            coordinator.shutdownNow();
            workers.shutdownNow();
        }
        // Stream may exit the JVM immediately after close, so allow the probes to reap HDC.
        try { workers.awaitTermination(250, TimeUnit.MILLISECONDS); }
        catch (InterruptedException cancelled) { Thread.currentThread().interrupt(); }
    }
}
