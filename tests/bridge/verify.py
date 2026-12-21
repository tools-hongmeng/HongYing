import os, sys, select, struct, subprocess, time
from pathlib import Path
def state(locked,power="AWAKE"):
    Path("next").write_text(f"{locked} {power}\n")
    Path("next").replace("state")
for name in ("calls","wakes","poke","burst","late","stall","stall-key","fail-move","wrong-coordinates","landscape","pause-idr","unknown-once","delay-3704","delay-3301"):
    Path(name).unlink(missing_ok=True)
state("true")
Path("queries").unlink(missing_ok=True)
Path("calls").touch()
p = subprocess.Popen([sys.argv[1], "-XX:-UsePerfData", "-Djava.io.tmpdir="+os.getcwd(), "-cp","mocks:sut","Stream","offline.invalid:0",str(Path("fake-hdc").resolve()),"0","120"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,bufsize=0)
def send(tag,body=b""):
    p.stdin.write(struct.pack(">BI",tag,len(body))+body)
def read(n):
    data=bytearray()
    while len(data)<n:
        assert select.select([p.stdout],[],[],3)[0], "timeout"
        chunk=os.read(p.stdout.fileno(),n-len(data))
        assert chunk, "early EOF"
        data+=chunk
    return bytes(data)
def event(expected,body=None,*,strict=False):
    for _ in range(10):
        tag,n=struct.unpack(">BI",read(5))
        assert 0<n<4096
        payload=read(n)
        if not strict and tag in (2,4) and tag!=expected: continue
        assert tag==expected and (body is None or payload==body),(expected,body,tag,payload)
        return payload
    raise AssertionError("too many status events")
def ack(tag,body=b""):
    send(tag,body);event(5,bytes([tag]),strict=tag==10)
def point(x,y,w=1320,h=2232):
    return struct.pack(">4I",w,h,x,y)
tap=point(15,17)
keys=[(1,tap),(3,b""),(4,b""),(10,b""),(5,"你好".encode())]
def wait_for(predicate,seconds=2):
    end=time.monotonic()+seconds
    while not predicate():
        assert time.monotonic()<end,calls()
        time.sleep(0.005)
def marks():
    return [x for x in calls() if x.startswith(("DOWN ","MOVE ","UP "))]
def controls():
    return [x for x in calls() if x.startswith(("DOWN ","MOVE ","UP ","COMMAND "))]
def stall_move(x,y):
    waiting=calls().count("WAIT")
    Path("stall").touch()
    send(12,point(x,y))
    wait_for(lambda: calls().count("WAIT")>waiting)
def barrier(n=1):
    # The read thread schedules an IDR after preceding inputs. Any touch ACK would break framing here.
    send(6)
    event(1,bytes([0,0,0,1,0x65,41+n]))
def live_touch():
    first=len(marks())
    send(11,tap)
    wait_for(lambda: marks()[first:]==["DOWN 15 17"])
    send(12,point(22,23))
    wait_for(lambda: marks()[first:]==["DOWN 15 17","MOVE 22 23"])
    return first
def released(first):
    wait_for(lambda: marks()[first:]==["DOWN 15 17","MOVE 22 23","UP 22 23"])

def calls():
    return Path("calls").read_text().splitlines()
def check_blocked():
    time.sleep(0.06)
    before=calls()
    Path("poke").touch()
    send(6)
    time.sleep(0.1)
    send(11,tap);send(12,point(91,93));send(13,tap);send(14)
    for tag,payload in keys: ack(tag,payload)
    assert calls()[len(before):]==(["PUSH"] if before else ["NO_CAPTURE"]),calls()
def resume(n):
    state("false")
    event(7);event(1,b"\x00\x00\x00\x01\x65" + bytes([41+n]))
    time.sleep(0.05)
    Path("poke").touch();event(1,b"\x00\x00\x00\x01\x41" + bytes([41+n]))
try:
    # The one-off name and the lock check are independent, in either order.
    initial = {6, 9}
    while initial:
        tag,n=struct.unpack(">BI",read(5))
        assert 0<n<4096
        payload=read(n)
        if tag==2: continue
        assert tag in initial,tag
        if tag==9: assert payload=="Example 测试机 7+".encode()
        initial.remove(tag)
    print("PASS independent UTF-8 market name and lock state")
    time.sleep(0.1)
    check_blocked();print("PASS locked, video blocked and 5 ACKs, zero controls")
    assert calls()==["NO_CAPTURE"],calls()
    resume(1);print("PASS unlock, resume before first IDR + exact direct ByteBuffer slice")
    for op,body in keys:
        ack(op,body)
        event(1,bytes([0,0,0,1,0x65,42]))
    assert marks()==["DOWN 15 17","UP 15 17"],calls()
    commands=[x for x in calls() if x.startswith("COMMAND ")]
    assert commands==["COMMAND uitest uiInput keyEvent Back","COMMAND uitest uiInput keyEvent Home",
        "COMMAND uinput -T -m 660 2230 660 1410 -k 450 220","COMMAND uitest uiInput text '你好'"],commands
    print("PASS tap, back, home, portrait recents gesture and text ACK")
    Path("wrong-coordinates").touch()
    send(10)
    event(4,"手机未确认最近任务手势，请核对画面".encode())
    event(5,bytes([10]))
    event(1,bytes([0,0,0,1,0x65,42]))
    Path("wrong-coordinates").unlink()
    print("PASS mismatched recents gesture coordinates produce a notice")
    # Hold the first large frame in the pipe while another writer sends an ACK.
    Path("pause-idr").touch()
    Path("burst").touch()
    sizes=[2*1024*1024+13,7,1024*1024+29,3]
    pattern=bytes(range(256))
    receipts=0
    for i in range(5):
        tag,n=struct.unpack(">BI",read(5))
        if i==0:
            assert (tag,n)==(1,sizes[0])
            before=len(controls())
            send(3)
            wait_for(lambda: controls()[before:]==[commands[0]])
            Path("burst").touch()  # Interrupt the callback while its large frame is still in flight.
            wait_for(lambda: "INTERRUPTED" in calls())
        if tag==5:
            assert n==1 and read(n)==bytes([3])
            receipts+=1
        else:
            assert tag==1 and n==sizes.pop(0),(tag,n)
            assert read(n)==pattern*(n//256)+pattern[:n%256]
    assert not sizes and receipts==1
    wait_for(lambda: "BURST" in calls())
    print("PASS direct and heap slices, mid-frame and preexisting interrupts, concurrent ACK")
    # Rotate while Recents is queued behind Back. Use the new dimensions at execution.
    before=len(controls())
    waiting=calls().count("WAIT")
    queries=calls().count("SIZE")
    Path("stall-key").touch()
    send(3)
    wait_for(lambda: calls().count("WAIT")>waiting)
    send(4);send(1,tap);send(10);send(3)
    Path("landscape").touch()
    send(9)
    wait_for(lambda: calls().count("SIZE")>queries)
    Path("stall-key").unlink()
    for op in (3,4,1,10,3): event(5,bytes([op]),strict=True)
    landscape="COMMAND uinput -T -m 1116 1318 1116 834 -k 450 220"
    assert controls()[before:]==commands[:2]+[landscape,commands[0]],controls()[before:]
    queries=calls().count("SIZE")
    Path("landscape").unlink()
    send(9)
    wait_for(lambda: calls().count("SIZE")>queries)
    time.sleep(0.15)
    Path("pause-idr").unlink()
    print("PASS rotation recomputes queued recents at 2232x1320, preserves Back/Home and drops old tap")
    first=live_touch()
    send(13,point(91,93))
    wait_for(lambda: marks()[first:]==["DOWN 15 17","MOVE 22 23","UP 91 93"])
    send(12,tap);send(13,tap);send(14);barrier()
    assert len(marks())==first+3
    print("PASS down and move delivered before up, no touch ACKs, orphan move/up ignored")
    first=live_touch()
    send(14);released(first)
    first=live_touch()
    send(11,point(33,34));send(13,point(49,50))
    wait_for(lambda: marks()[first:]==["DOWN 15 17","MOVE 22 23","UP 22 23","DOWN 33 34","UP 49 50"])
    first=live_touch()
    send(13,point(1320,2232));released(first)
    first=live_touch()
    send(12,point(50,60,2232,1320));released(first)
    first=live_touch()
    queries=calls().count("SIZE")
    send(9);released(first)
    wait_for(lambda: calls().count("SIZE")>queries)
    time.sleep(0.02)
    first=live_touch()
    Path("fail-move").touch();send(12,point(72,76));released(first);Path("fail-move").unlink()
    barrier()
    print("PASS cancel, size mismatch, size refresh and SDK failure release last good position")
    first=len(marks())
    send(11,tap);stall_move(31,32)
    for i in range(101,301): send(12,point(i,i+1))
    send(13,point(401,402))
    barrier()
    Path("stall").unlink()
    wait_for(lambda: marks()[first:]==["DOWN 15 17","MOVE 31 32","MOVE 300 301","UP 401 402"])
    print("PASS slow SDK coalesces 200 queued moves to last point without losing up")
    before=len(controls())
    send(11,tap);stall_move(31,32)
    send(12,point(66,68));send(13,point(67,69))
    send(4);send(10);send(1,tap);send(1,point(18,21))
    send(11,point(100,140));send(12,point(100,80));send(13,point(100,66))
    send(5,"你好".encode());send(3)
    barrier()
    Path("pause-idr").touch()
    time.sleep(0.72)
    assert controls()[before:]==["DOWN 15 17"],controls()
    Path("stall").unlink()
    for op in (4,10,1,1,5,3): event(5,bytes([op]))
    assert controls()[before:]==["DOWN 15 17","MOVE 31 32","MOVE 66 68","UP 67 69",
        commands[1],commands[2],"DOWN 15 17","UP 15 17","DOWN 18 21","UP 18 21",
        "DOWN 100 140","MOVE 100 80","UP 100 66",commands[3],commands[0]],controls()[before:]
    time.sleep(0.15)
    Path("pause-idr").unlink()
    print("PASS 720ms SDK stall preserves gestures, navigation, rapid taps, text and all ACKs in order")
    before=len(controls())
    send(11,tap);stall_move(80,81)
    for _ in range(400): send(4)
    send(13,point(100,101))
    barrier()
    Path("stall").unlink()
    event(4,"操作积压过多，已清空队列，请重试".encode())
    assert controls()[before:]==["DOWN 15 17","MOVE 80 81","UP 80 81"],controls()[before:]
    print("PASS flood clears backlog, releases once and recovers without ACK storm")
    first=live_touch()
    before=len(controls())
    stall_move(44,45)
    send(1,tap);send(4);send(10);send(5,"你好".encode());send(11,tap);send(13,tap)
    barrier()
    state("true");event(6)
    Path("stall").unlink()
    for op in (1,4,10,5): event(5,bytes([op]))
    wait_for(lambda: "STOP 1" in calls())
    assert controls()[before:]==["MOVE 44 45","UP 44 45"],controls()[before:]
    assert calls().index("STOP 1")>calls().index("UP 44 45")
    check_blocked()
    print("PASS re-lock during SDK stall releases before capture stops, blocks queued and new controls")
    state("unknown");event(8);check_blocked();print("PASS unknown status signals connection check instead of lock and fails closed")
    assert "STOP 1" in calls(),calls()
    resume(2)
    Path("late").touch()
    time.sleep(0.08)
    assert "LATE" in calls(),calls()
    before=len(marks());ack(1,tap);assert marks()[before:]==["DOWN 15 17","UP 15 17"]
    event(1,bytes([0,0,0,1,0x65,43]))
    print("PASS new generation active, stale onReady/onData/onException suppressed")
    first=live_touch()
    Path("unknown-once").touch()
    released(first)  # The single failed probe has suspended controls.
    before=len(controls())
    pushes=calls().count("PUSH")
    Path("poke").touch()
    wait_for(lambda: calls().count("PUSH")>pushes)
    ack(3)
    assert len(controls())==before,controls()[before:]
    # The next probe resumes the same capture. Any 6/7/8 or leaked frame fails here.
    event(1,bytes([0,0,0,1,0x65,43]),strict=True)
    time.sleep(1.1)  # Let the superseded status timer run.
    ack(1,tap)
    event(1,bytes([0,0,0,1,0x65,43]),strict=True)
    assert controls()[before:]==["DOWN 15 17","UP 15 17"],controls()[before:]
    assert "STOP 2" not in calls() and calls().count("START 2")==1,calls()
    print("PASS one failed probe gates frames/input, resumes controls without lock UI or capture restart")
    # A delayed but valid reply must not be killed as the old 750ms deadline did.
    first=live_touch()
    for service in (3704,3301): Path("delay-"+str(service)).touch()
    released(first)
    before=len(controls())
    ack(4)
    assert len(controls())==before
    event(1,bytes([0,0,0,1,0x65,43]),strict=True)
    assert "STOP 2" not in calls()
    print("PASS 1.55s paired probes pause stale input and recover on the original stream without a lock page")
    state("unknown")
    event(8)
    check_blocked()
    assert "STOP 2" not in calls()
    resume(2)
    assert "STOP 2" not in calls() and calls().count("START 2")==1
    print("PASS visible connection check recovers without restarting capture")
    state("unknown")
    event(8)
    wait_for(lambda: "STOP 2" in calls(),9)
    check_blocked()
    print("PASS sustained unknown after live video stops capture and blocks controls")
    resume(3)
    state("false","SLEEP");event(6);check_blocked();time.sleep(0.3)
    assert Path("wakes").read_text()=="wake\n"
    print("PASS sleep blocks video and controls, one simulated wake")
    resume(4)
    Path("pause-idr").touch()
    paused=time.monotonic()
    first=live_touch()
    wait_for(lambda: len(marks())==first+3,6.5);released(first)
    print("PASS missing up released after 5 seconds of inactivity")
    time.sleep(max(0,paused+8.2-time.monotonic()))
    before=len(controls())
    send(3);send(4);send(10)
    send(11,tap);send(12,point(91,93));send(13,tap)
    send(1,tap);send(5,"你好".encode())
    for op in (3,4,10,1,5): event(5,bytes([op]))
    assert controls()[before:]==commands[:3]+["DOWN 15 17","MOVE 91 93","UP 15 17",
        "DOWN 15 17","UP 15 17",commands[3]],controls()[before:]
    Path("pause-idr").unlink()
    barrier(4)
    print("PASS 8.2s without frames allows navigation, drag, tap and text without waiting for a frame")
    # Only the initial frame can trigger a one-time encoder retry. A long-lived
    # still image above did not stop capture or lose an input.
    state("true");event(6)
    Path("pause-idr").touch()
    state("false");event(7)
    wait_for(lambda: "START 6" in calls(),10)
    assert calls().count("STOP 5")==1
    Path("pause-idr").unlink()
    barrier(6)
    print("PASS missing first frame restarts just the encoder and requests a fresh picture")
    first=live_touch()
    p.stdin.close()
    assert p.wait(timeout=3)==0 and [x for x in calls() if x.startswith(("START","STOP"))]==[
        f"{action} {n}" for n in range(1,7) for action in ("START","STOP")],calls()
    released(first)
    assert calls()[-1]=="STOP 6",calls()
    assert Path("queries").read_text()=="name\n"
    assert not any("keyEvent 2210" in x for x in calls()),calls()
    print("PASS EOF and clean shutdown")
finally:
    if p.poll() is None:
        p.kill();p.wait()
