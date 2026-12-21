"""Drive the production Rust and Java processes with a fake HDC and phone."""
import shutil
import struct
import subprocess
import sys
import time
from pathlib import Path

base = Path.cwd()
runtime = base / "offline"
live = runtime / "live"
resources = runtime / "Resources"
tools = resources / "runtime"
live.mkdir(parents=True)
(tools / "jre/bin").mkdir(parents=True)
(tools / "jre/bin/java").symlink_to(Path(sys.argv[2]).resolve())
shutil.copy2(Path(__file__).with_name("hdc"), tools / "hdc")
shutil.copytree(base / "sut", resources / "classes")
shutil.copytree(base / "mocks", resources / "classes", dirs_exist_ok=True)

def wait(predicate, seconds=5):
    deadline = time.monotonic() + seconds
    while not predicate():
        assert proc.poll() is None, "early MirrorCore exit"
        assert time.monotonic() < deadline, "no response"
        time.sleep(0.002)

def point(tag, y):
    proc.stdin.write(struct.pack(">B5I", tag, 16, 1320, 2232, 600, y))

def calls():
    return (session / "calls").read_text().splitlines()

def start_core():
    # Only temporary classes are on this classpath. No real JAR or device.
    return subprocess.Popen([sys.argv[1], "192.168.78.9:12345", live, resources, "50"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)

proc = start_core()
try:
    wait(lambda: any(live.glob("session-*/checking")))
    session, = live.glob("session-*")
    assert "SIZE" in calls()
    assert (live / "hdc-home").stat().st_mode & 0o777 == 0o700
    assert session.stat().st_mode & 0o777 == 0o700
    assert not list(resources.rglob("last-address"))
    assert not list(resources.rglob("hdckey*"))
    point(11, 1800)
    start = time.monotonic()
    for i in range(1, 61):
        point(12, 1800 - 20*i)
        time.sleep(max(0, start + i / 120 - time.monotonic()))
    wait(lambda: "MOVE 600 600" in calls())
    moves = [int(line.split()[2]) for line in calls() if line.startswith("MOVE ")]
    assert 2 <= len(moves) <= 60 and moves == sorted(set(moves), reverse=True), moves
    assert not any(line.startswith("UP ") for line in calls())
    point(13, 600)
    wait(lambda: "UP 600 600" in calls())
    assert not (session / "checked").exists(), "control was blocked by list targets"
    print(f"PASS {len(moves)}/60 moves delivered before release during a 1 s HDC stall")
    back = "COMMAND uitest uiInput keyEvent Back"
    home = "COMMAND uitest uiInput keyEvent Home"
    recents = "COMMAND uinput -T -m 660 2230 660 1410 -k 450 220"
    first = len(calls())
    point(11, 1700)
    point(12, 1550)
    proc.stdin.write(struct.pack(">BI", 14, 0) + struct.pack(">BI", 10, 0))
    wait(lambda: recents in calls()[first:])
    cancelled = ["DOWN 600 1700", "UP 600 1550", recents]
    actual = [v for v in calls()[first:] if v.startswith(("COMMAND ", "DOWN ", "UP "))]
    assert actual == cancelled, actual
    print("PASS scroll cancellation before recent tasks through MirrorCore and Stream")
    # One burst, no waiting for receipts between keys. A final tap marks the end
    # of the same serial action queue, so dropped or duplicated keys are visible.
    keys = [(3, back), (4, home), (10, recents), (3, back), (3, back), (4, home)]
    proc.stdin.write(b"".join(struct.pack(">BI", tag, 0) for tag, _ in keys))
    point(1, 1000)
    wait(lambda: "UP 600 1000" in calls()[first:])
    actual = [v for v in calls()[first:] if v.startswith(("COMMAND ", "DOWN ", "UP "))]
    expected = cancelled + [command for _, command in keys]
    assert actual == expected + ["DOWN 600 1000", "UP 600 1000"], actual
    print("PASS rapid navigation preserves order, repeated keys and the following tap")
    wait(lambda: (session / "checked").exists())
    proc.stdin.close()
    result = proc.wait(timeout=6)
    assert result == 0, (result, proc.stdout.read().decode("utf-8", errors="replace"))
    assert not session.exists()
    print("PASS intentional disconnect during HDC health check exits cleanly")
finally:
    if proc.poll() is None:
        proc.stdin.close()
        proc.wait(timeout=9)

probes = live / "probes"
probes.touch()
proc = start_core()
try:
    wait(lambda: "timeout" in probes.read_text())
    session, = live.glob("session-*")
    wait(lambda: probes.read_text().count("ok") == 1, seconds=6)
    point(1, 900)
    wait(lambda: "UP 600 900" in calls())
    print("PASS a timed-out health check recovers without tearing down input")
    wait(lambda: probes.read_text().count("ok") == 2)
    point(1, 800)
    wait(lambda: "UP 600 800" in calls())
    assert [s for s in calls() if s.startswith(("START ", "STOP "))] == ["START 1"]
    print("PASS one missing target after recovery preserves the same capture")
    result = proc.wait(timeout=6)
    output = proc.stdout.read()
    assert probes.read_text().splitlines() == ["timeout", "ok", "missing", "ok", "failed", "failed"]
    assert result == 1 and "无线连接已断开".encode() in output, (result, output)
    assert not session.exists()
    print("PASS two consecutive failed health checks end the session and clean up")
finally:
    if proc.poll() is None:
        proc.stdin.close()
        proc.wait(timeout=9)
