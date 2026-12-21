import java.nio.file.*;
import java.util.concurrent.*;
import java.util.function.BooleanSupplier;

/** Run inside the isolated test directory. No phone, network or real HDC. */
public final class ScreenMonitorTest {
    private static final String FAKE = """
        #!/bin/sh
        set -eu
        cd "${0%/*}"
        [ "$1" = -p ] && [ "$2" = -s ] && [ "$3" = 127.0.0.1:7352 ] &&
        [ "$4" = -t ] && [ "$5" = 192.0.2.2:1234 ] && [ "$6" = shell ] || exit 20
        shift 6
        if [ "$1" = param ]; then
            [ "$#" -eq 3 ] && [ "$2" = get ] && [ "$3" = const.product.name ] || exit 26
            echo name >> queries
            if [ -f slow-name ]; then
                echo $$ >> blocked
                exec /bin/sleep 30
            fi
            if [ -f failed-name ]; then
                echo "Example Phone"
                exit 3
            fi
            echo 'Get parameter "const.product.name" fail! errNum is:1!'
            exit 0
        fi
        if [ "$1" = power-shell ]; then
            [ "$#" -eq 2 ] && [ "$2" = wakeup ] || exit 21
            echo wake >> wakes
            [ ! -f failwake ] || { echo private; exit 3; }
            echo "WakeupDevice is called"
            exit 0
        fi
        [ "$#" -eq 5 ] && [ "$1" = hidumper ] && [ "$2" = -s ] && [ "$4" = -a ] || exit 22
        if [ "$3" = 3704 ]; then
            [ "$5" = -all ] || exit 23
        elif [ "$3" = 3301 ]; then
            [ "$5" = -s ] || exit 24
        else
            exit 25
        fi
        read -r lock power < sample
        echo "$3" >> probes
        if [ "$lock" = delayed ]; then
            echo "$3" >> delayed
            /bin/sleep 1.55
            lock=false
        elif [ "$lock" = skew ]; then
            if [ "$3" = 3301 ]; then /bin/sleep 1.55; fi
            lock=false
        elif [ "$lock" = positive ]; then
            if [ "$3" = 3301 ]; then
                echo $$ >> blocked
                exec /bin/sleep 30
            fi
            lock=true
        fi
        if [ "$lock" = blocked ]; then
            echo $$ >> blocked
            exec /bin/sleep 30
        fi
        if [ "$3" = 3704 ]; then
            echo ' * screenState true screen on / off status'
            echo ' * deviceLocked false 100'
            case "$lock" in
                large)
                    i=0
                    while [ "$i" -lt 430 ]; do
                        echo 'aabbccddeeffgghhiijjkkllmmnnooppqqrrssttuuvvwwxxyyzz0123456789'
                        i=$((i+1))
                    done
                    echo ' * screenLocked false 100';;
                huge) echo ' * screenLocked false 100'; exec /usr/bin/head -c 262144 /dev/zero;;
                missing) echo 'private';;
                duplicate) echo ' * screenLocked true 101'; echo ' * screenLocked false 100';;
                invalid) echo ' * screenLocked false 100'; exit 3;;
                *) printf ' * screenLocked  \\t\\t%s\\t\\t100\\r\\n' "$lock";;
            esac
        else
            printf 'Current State: %s  Reason: 34  Time: 300594166\\r\\n' "$power"
        fi
        """;
    private final Path dir;
    private final BlockingQueue<ScreenMonitor.State> states = new LinkedBlockingQueue<>();
    private final BlockingQueue<String> notices = new LinkedBlockingQueue<>();
    private final BlockingQueue<String> names = new LinkedBlockingQueue<>();
    private final ScreenMonitor monitor;

    ScreenMonitorTest() throws Exception {
        dir = Files.createTempDirectory(Path.of(".").toAbsolutePath(), "fake-");
        Path exe = Files.writeString(dir.resolve("test hdc"), FAKE);
        check(exe.toFile().setExecutable(true), "executable");
        monitor = new ScreenMonitor("192.0.2.2:1234", exe.toString(), "7352",
                states::add, notices::add, names::add);
    }
    void set(String sample) throws Exception {
        Path next = Files.writeString(dir.resolve("new"), sample + "\n");
        Files.move(next, dir.resolve("sample"), StandardCopyOption.ATOMIC_MOVE);
    }
    int count(String name) {
        try { return Files.readAllLines(dir.resolve(name)).size(); }
        catch (java.io.IOException e) { return 0; }
    }
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }
    static void waitFor(BooleanSupplier predicate, long budget, String failure) throws Exception {
        long end = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(budget);
        while (!predicate.getAsBoolean()) {
            check(System.nanoTime() < end, failure);
            Thread.sleep(5);
        }
    }
    void expect(ScreenMonitor.State state, int millis) throws Exception {
        ScreenMonitor.State actual = states.poll(millis, TimeUnit.MILLISECONDS);
        check(actual == state, "expected " + state + ", got " + actual);
        check(monitor.isUnlocked() == (state == ScreenMonitor.State.UNLOCKED), "unlocked gate");
    }
    void verifyKilled(int millis) throws Exception {
        for (String pid : Files.readAllLines(dir.resolve("blocked"))) {
            long id = Long.parseLong(pid);
            waitFor(() -> ProcessHandle.of(id).isEmpty(), millis, "child still running");
        }
    }
    void cycles() throws Exception {
        set("true INACTIVE");
        long start = System.nanoTime();
        monitor.start();
        monitor.start();
        expect(ScreenMonitor.State.LOCKED, 1600);
        waitFor(() -> count("wakes") == 1, 300, "first wake");
        System.out.println("initial wake " + (System.nanoTime() - start)/1_000_000 + " ms");
        set("true AWAKE");
        Thread.sleep(500);
        check(states.isEmpty() && count("wakes") == 1, "awake locked");
        set("missing INACTIVE");
        expect(ScreenMonitor.State.UNKNOWN, 400);
        set("true SLEEP");
        expect(ScreenMonitor.State.LOCKED, 400);
        Thread.sleep(520);
        check(count("wakes") == 1, "no repeating auto wake across unknown");
        start = System.nanoTime();
        set("false DIM");
        expect(ScreenMonitor.State.UNLOCKED, 420);
        System.out.println("unlock detection " + (System.nanoTime() - start)/1_000_000 + " ms");
        set("false AWAKE");
        Thread.sleep(800);
        check(states.isEmpty() && monitor.isUnlocked(), "no duplicate unlocked callback");
        set("true SLEEP");
        expect(ScreenMonitor.State.LOCKED, 950);
        waitFor(() -> count("wakes") == 2, 300, "next cycle wake");
        Thread.sleep(1080);
        for (int i = 0; i < 20; ++i) monitor.wake();
        waitFor(() -> count("wakes") == 3, 300, "manual wake");
        set("false AWAKE");
        expect(ScreenMonitor.State.UNLOCKED, 450);
        check(count("wakes") == 3 && notices.isEmpty(), "manual debounce");
        set("true INACTIVE");
        expect(ScreenMonitor.State.LOCKED, 950);
        waitFor(() -> count("wakes") == 4, 300, "rapid re-lock after manual wake");
        check(count("queries") == 1 && names.isEmpty(), "single query, no failure diagnostic");
    }
    void marketName() throws Exception {
        String full = "机".repeat(32);
        check(ScreenMonitor.marketName(full + " \r\n").equals(full), "96 UTF-8 bytes");
        check(ScreenMonitor.marketName("  Example  Phone 7+ \n").equals("Example  Phone 7+"), "name spacing");
        for (String bad : new String[]{"", " \n", "UNKNOWN", "default", "null", "N/A", "未知",
                "Permission denied", "Get parameter \"const.product.name\" fail! errNum is:1!\n",
                "Phone\nOther", "Phone\n\n", "\nPhone", "A\tB", "Phone\0", "Test\u202e",
                "Bad\ufffd", full+"X", "X".repeat(97)}) {
            check(ScreenMonitor.marketName(bad).isEmpty(), "invalid market name");
        }
        Files.createFile(dir.resolve("slow-name"));
        set("true INACTIVE");
        monitor.start();
        waitFor(() -> count("blocked")==1, 1200, "name query started");
        expect(ScreenMonitor.State.LOCKED, 700);
        waitFor(() -> count("wakes")==1, 350, "wake while name pending");
        set("false AWAKE");
        expect(ScreenMonitor.State.UNLOCKED, 500);
        verifyKilled(1300);
        check(count("queries")==1 && names.isEmpty() && notices.isEmpty(), "name timeout is silent");
        System.out.println("PASS market name size, framing, failure, timeout and independent lock checks");
    }
    void failedName() throws Exception {
        Files.createFile(dir.resolve("failed-name"));
        set("false AWAKE");
        monitor.start();
        expect(ScreenMonitor.State.UNLOCKED, 1200);
        waitFor(() -> count("queries")==1 && count("probes")>=4, 1200, "failed name query");
        check(names.isEmpty() && notices.isEmpty(), "nonzero exit with plausible name");
    }
    void unknown() throws Exception {
        set("missing INACTIVE");
        monitor.start();
        expect(ScreenMonitor.State.UNKNOWN, 1600);
        for (String sample : new String[]{"duplicate INACTIVE", "invalid AWAKE", "false UNKNOWN"}) {
            set(sample);
            Thread.sleep(300);
            check(states.isEmpty() && !monitor.isUnlocked() && count("wakes") == 0, sample);
        }
        set("true UNKNOWN");
        expect(ScreenMonitor.State.LOCKED, 450);
        Thread.sleep(300);
        check(count("wakes") == 0, "unknown power must not wake");
        Files.createFile(dir.resolve("failwake"));
        monitor.wake();
        String note = notices.poll(350, TimeUnit.MILLISECONDS);
        check(note != null && !note.contains("private"), "redacted wake failure");
        set("false AWAKE");
        expect(ScreenMonitor.State.UNLOCKED, 450);
        set("blocked AWAKE");
        waitFor(() -> count("blocked") == 2, 1000, "parallel probes");
        waitFor(() -> !monitor.isUnlocked(), 1000, "timeout gate");
        expect(ScreenMonitor.State.UNKNOWN, 400);
        set("false AWAKE");
        verifyKilled(4000);
        expect(ScreenMonitor.State.UNLOCKED, 1200);
    }
    void output() throws Exception {
        set("large AWAKE");
        monitor.start();
        expect(ScreenMonitor.State.UNLOCKED, 1800);
        set("huge AWAKE");
        expect(ScreenMonitor.State.UNKNOWN, 1000);
        set("large AWAKE");
        expect(ScreenMonitor.State.UNLOCKED, 1000);
    }
    void freshness() throws Exception {
        set("skew AWAKE");
        monitor.start();
        expect(ScreenMonitor.State.UNKNOWN, 3300);
        set("false AWAKE");
        expect(ScreenMonitor.State.UNLOCKED, 1000);
        set("delayed AWAKE");
        waitFor(() -> count("delayed")==2, 950, "parallel slow probes");
        expect(ScreenMonitor.State.UNKNOWN, 1150);
        // Both child processes read "unlocked" before sleeping. Lock while
        // their responses are still in flight. No stale UNLOCKED may escape.
        set("true AWAKE");
        expect(ScreenMonitor.State.LOCKED, 1700);
        set("false AWAKE");
        expect(ScreenMonitor.State.UNLOCKED, 650);
        System.out.println("PASS stale paired responses cannot unlock a phone locked mid-query");
        set("positive AWAKE");
        expect(ScreenMonitor.State.LOCKED, 950);
        waitFor(() -> count("blocked")==1, 300, "power probe still pending");
        monitor.close();
        verifyKilled(350);
    }
    void cancel() throws Exception {
        set("blocked AWAKE");
        monitor.start();
        waitFor(() -> count("blocked") == 2, 1600, "started both");
        monitor.close();
        verifyKilled(350);
        monitor.start();
        monitor.wake();
        Thread.sleep(250);
        check(count("probes") == 2 && count("wakes") == 0 && states.isEmpty(), "no work after close");
    }
    void cleanup() throws Exception {
        monitor.close();
        check(!monitor.isUnlocked(), "closed gate");
        try (var paths = Files.list(dir)) {
            for (var file : paths.toList()) Files.delete(file);
        }
        Files.delete(dir);
    }
    public static void main(String[] args) throws Exception {
        for (int i = 0; i < 7; i++) {
            var test = new ScreenMonitorTest();
            try {
                if (i == 0) test.cycles();
                if (i == 1) test.unknown();
                if (i == 2) test.cancel();
                if (i == 3) test.output();
                if (i == 4) test.freshness();
                if (i == 5) test.marketName();
                if (i == 6) test.failedName();
            } finally { test.cleanup(); }
        }
        System.out.println("PASS cycles, manual debounce, unknown/invalid, timeout, cancel, large reports, expiry, skew, immediate lock");
    }
}
