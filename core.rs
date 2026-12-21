// One local HDC server and one video session. The UI owns stdin's lifetime.
use std::{
    env, fs,
    io::{self, BufWriter, Read, Write},
    net::{SocketAddrV4, TcpListener},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc::{Receiver, RecvTimeoutError, sync_channel},
    },
    thread,
    time::{Duration, Instant},
};
type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
fn event(tag: u8, data: &str) {
    let mut o = io::stdout().lock();
    let _ = o
        .write_all(&[tag])
        .and_then(|_| o.write_all(&(data.len() as u32).to_be_bytes()))
        .and_then(|_| o.write_all(data.as_bytes()))
        .and_then(|_| o.flush());
}
fn address(arg: &str) -> Result<SocketAddrV4> {
    let a = arg
        .parse::<SocketAddrV4>()
        .map_err(|_| "请按手机所示填写 IPv4 地址和端口")?;
    if !a.ip().is_private() || a.port() == 0 {
        return Err("只连接同一 Wi-Fi 下的私有 IPv4 地址".into());
    }
    Ok(a)
}
#[derive(Debug, PartialEq)]
enum Input {
    Tap([u8; 16]),
    TouchDown([u8; 16]),
    TouchMove([u8; 16]),
    TouchUp([u8; 16]),
    CancelTouch,
    Back,
    Home,
    Recents,
    Text(String),
    KeyFrame,
    Wake,
    Geometry,
}
impl Input {
    fn read(input: &mut impl Read) -> io::Result<Self> {
        let mut header = [0; 5];
        input.read_exact(&mut header)?;
        let n = u32::from_be_bytes(header[1..].try_into().unwrap());
        match (header[0], n) {
            (tag @ (1 | 11..=13), 16) => {
                let mut b = [0; 16];
                input.read_exact(&mut b)?;
                Ok(match tag {
                    1 => Self::Tap(b),
                    11 => Self::TouchDown(b),
                    12 => Self::TouchMove(b),
                    _ => Self::TouchUp(b),
                })
            }
            (3, 0) => Ok(Self::Back),
            (4, 0) => Ok(Self::Home),
            (6, 0) => Ok(Self::KeyFrame),
            (8, 0) => Ok(Self::Wake),
            (9, 0) => Ok(Self::Geometry),
            (10, 0) => Ok(Self::Recents),
            (14, 0) => Ok(Self::CancelTouch),
            (5, 1..=1200) => {
                let mut b = vec![0; n as usize];
                input.read_exact(&mut b)?;
                Ok(Self::Text(
                    String::from_utf8(b).map_err(|_| io::ErrorKind::InvalidData)?,
                ))
            }
            _ => Err(io::ErrorKind::InvalidData.into()),
        }
    }
    fn send(&self, out: &mut impl Write) -> io::Result<()> {
        let (tag, data): (u8, &[u8]) = match self {
            Self::Tap(b) => (1, b),
            Self::TouchDown(b) => (11, b),
            Self::TouchMove(b) => (12, b),
            Self::TouchUp(b) => (13, b),
            Self::CancelTouch => (14, &[]),
            Self::Back => (3, &[]),
            Self::Home => (4, &[]),
            Self::Recents => (10, &[]),
            Self::KeyFrame => (6, &[]),
            Self::Wake => (8, &[]),
            Self::Geometry => (9, &[]),
            Self::Text(t) => (5, t.as_bytes()),
        };
        out.write_all(&[tag])?;
        out.write_all(&(data.len() as u32).to_be_bytes())?;
        out.write_all(data)?;
        out.flush()
    }
}
type Controls = Receiver<Input>;

// Keep the most recent of adjacent moves. Never merge across a release, a new
// contact, a geometry change, or a discrete command.
fn forward(controls: Controls, mut out: impl Write, closed: &AtomicBool) -> io::Result<()> {
    let mut pending = None;
    while !closed.load(Ordering::Acquire) {
        let mut input = match pending.take() {
            Some(next) => next,
            None => match controls.recv_timeout(Duration::from_millis(25)) {
                Ok(next) => next,
                Err(RecvTimeoutError::Timeout) => continue,
                Err(RecvTimeoutError::Disconnected) => break,
            },
        };
        if matches!(input, Input::TouchMove(_)) {
            for _ in 0..32 {
                match controls.try_recv() {
                    Ok(next @ Input::TouchMove(_)) => input = next,
                    Ok(next) => {
                        pending = Some(next);
                        break;
                    }
                    Err(_) => break,
                }
            }
        }
        // The session may have ended while waiting for or coalescing input.
        if closed.load(Ordering::Acquire) {
            break;
        }
        input.send(&mut out)?;
    }
    Ok(())
}
struct Job(Child);
impl Drop for Job {
    fn drop(&mut self) {
        if matches!(self.0.try_wait(), Ok(None)) {
            let _ = self.0.kill();
        }
        let _ = self.0.wait();
    }
}
struct Link {
    server: Job,
    hdc: PathBuf,
    port: String,
    phone: String,
    closed: Arc<AtomicBool>,
    state: PathBuf,
    tmp: PathBuf,
}
fn environment(cmd: &mut Command, state: &std::path::Path, tmp: &std::path::Path, port: &str) {
    cmd.env("OHOS_HDC_SERVER_PORT", port)
        .env("HOME", state.join("hdc-home"))
        .env("TMPDIR", tmp)
        .current_dir(tmp);
}
impl Link {
    fn start(
        phone: SocketAddrV4,
        state: PathBuf,
        resources: &std::path::Path,
    ) -> Result<(Self, Controls)> {
        let hdc = resources.join("runtime/hdc");
        let port = TcpListener::bind("127.0.0.1:0")?
            .local_addr()?
            .port()
            .to_string();
        let tmp = state.join(format!("session-{}-{}", std::process::id(), port));
        use std::os::unix::fs::DirBuilderExt;
        fs::DirBuilder::new()
            .mode(0o700)
            .recursive(true)
            .create(state.join("hdc-home"))?;
        fs::DirBuilder::new().mode(0o700).create(&tmp)?;
        let mut cmd = Command::new(&hdc);
        environment(&mut cmd, &state, &tmp, &port);
        let server = Job(cmd
            .args(["-s", &format!("127.0.0.1:{port}"), "-m"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?);
        let closed = Arc::new(AtomicBool::new(false));
        let done = closed.clone();
        let (tx, controls) = sync_channel(32);
        thread::spawn(move || {
            let mut input = io::stdin().lock();
            while let Ok(c) = Input::read(&mut input) {
                if tx.send(c).is_err() {
                    break;
                }
            }
            done.store(true, Ordering::Release);
        });
        Ok((
            Self {
                server,
                hdc,
                port,
                phone: phone.to_string(),
                closed,
                state,
                tmp,
            },
            controls,
        ))
    }
    fn closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }
    fn hdc(&self, args: &[&str], limit: u64, exiting: bool) -> Result<String> {
        let mut cmd = Command::new(&self.hdc);
        environment(&mut cmd, &self.state, &self.tmp, &self.port);
        let mut child = Job(cmd
            .args(["-p", "-s", &format!("127.0.0.1:{}", self.port)])
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?);
        let start = Instant::now();
        while child.0.try_wait()?.is_none() {
            if !exiting && self.closed() {
                return Err("已取消".into());
            }
            if start.elapsed() > Duration::from_secs(limit) {
                return Err("无线连接超时，请核对手机上的 IP 和端口".into());
            }
            thread::sleep(Duration::from_millis(25));
        }
        if !child.0.wait()?.success() {
            return Err("无线调试命令执行失败".into());
        }
        let mut line = String::new();
        child.0.stdout.take().unwrap().read_to_string(&mut line)?;
        Ok(line.trim().to_string())
    }
    fn connected(&self) -> Result<bool> {
        Ok(self
            .hdc(&["list", "targets"], 4, false)?
            .lines()
            .any(|l| l.trim() == self.phone))
    }
    fn connect(&mut self) -> Result<()> {
        event(2, "请允许 Mac 访问本地网络，并在手机上确认无线调试");
        thread::sleep(Duration::from_millis(450));
        if self.server.0.try_wait()?.is_some() {
            return Err("调试服务启动失败，请关闭其他调试工具再试".into());
        }
        if self.hdc(&["tconn", &self.phone], 50, false)? != "Connect OK" {
            return Err("未能连接手机，请核对 Wi-Fi、地址及无线调试开关".into());
        }
        let start = Instant::now();
        while !self.connected()? {
            if start.elapsed() > Duration::from_secs(45) {
                return Err("等待手机授权超时，请确认后重连".into());
            }
            thread::sleep(Duration::from_millis(500));
        }
        if self.hdc(&["-t", &self.phone, "shell", "echo", "MIRROR_OK"], 6, false)? != "MIRROR_OK" {
            return Err("手机尚未允许调试，请在手机上授权".into());
        }
        Ok(())
    }
    fn stream(&mut self, resources: PathBuf, controls: Controls, frame_rate: u8) -> Result<()> {
        if self.closed() {
            return Ok(());
        }
        let runtime = resources.join("runtime");
        let mut cmd = Command::new(runtime.join("jre/bin/java"));
        environment(&mut cmd, &self.state, &self.tmp, &self.port);
        cmd.env_remove("JAVA_TOOL_OPTIONS")
            .env_remove("_JAVA_OPTIONS")
            .env_remove("JDK_JAVA_OPTIONS");
        let cp = env::join_paths([
            resources.join("classes"),
            runtime.join("hosScrcpy-1.0.18-beta.jar"),
        ])?;
        event(2, "无线调试已连接，正在建立视频通道…");
        if self.closed() {
            return Ok(());
        }
        let mut bridge = Job(cmd
            .args(["-Djava.awt.headless=true", "-XX:-UsePerfData", "-Xmx256m"])
            .arg(format!("-Duser.home={}", self.tmp.display()))
            .arg(format!("-Djava.io.tmpdir={}", self.tmp.display()))
            .arg("-cp")
            .arg(cp)
            .arg("Stream")
            .arg(&self.phone)
            .arg(&self.hdc)
            .arg(&self.port)
            .arg(frame_rate.to_string())
            .stdin(Stdio::piped())
            .stdout(Stdio::inherit())
            .stderr(Stdio::null())
            .spawn()?);
        // The HDC health check can block for seconds. It must never gate input.
        let writer = BufWriter::new(bridge.0.stdin.take().unwrap());
        let closed = self.closed.clone();
        let pump = thread::spawn(move || forward(controls, writer, &closed));
        let interval = Duration::from_secs(2);
        let retry = Duration::from_millis(500);
        let mut check = Instant::now() + interval;
        let mut rechecking = false;
        let outcome = loop {
            if self.closed() {
                break Ok(());
            }
            if bridge.0.try_wait()?.is_some() {
                break Err("视频进程已结束，请重新连接".into());
            }
            if Instant::now() >= check {
                let connected = self.connected();
                // Closing the UI pipe cancels an in-flight HDC check.
                if self.closed() {
                    break Ok(());
                }
                // A single failed or incomplete list is inconclusive. Only retry
                // in an established session. Never reconnect or replay input.
                let missed = !matches!(connected, Ok(true));
                if missed && rechecking {
                    break Err("无线连接已断开，请检查手机".into());
                }
                rechecking = missed;
                check = Instant::now() + if missed { retry } else { interval };
            }
            if pump.is_finished() && !self.closed() {
                break Err("操作通道已断开".into());
            }
            thread::sleep(Duration::from_millis(25));
        };
        self.closed.store(true, Ordering::Release);
        let end = Instant::now();
        while bridge.0.try_wait()?.is_none() && end.elapsed() < Duration::from_secs(4) {
            thread::sleep(Duration::from_millis(30));
        }
        drop(bridge);
        let _ = pump.join();
        outcome
    }
}
impl Drop for Link {
    fn drop(&mut self) {
        let _ = self.hdc(&["tconn", &self.phone, "-remove"], 2, true);
        let _ = self.server.0.kill();
        let _ = self.server.0.wait();
        // Only the private, freshly-created per-run directory is owned by this instance.
        let _ = fs::remove_dir_all(&self.tmp);
    }
}
fn run() -> Result<()> {
    let mut args = env::args().skip(1);
    let phone = address(&args.next().ok_or("未提供地址")?)?;
    let state = PathBuf::from(args.next().ok_or("缺少数据目录")?).canonicalize()?;
    let resources = PathBuf::from(args.next().ok_or("缺少投屏组件")?).canonicalize()?;
    let frame_rate = match args.next().as_deref() {
        Some("50") => 50,
        Some("120") => 120,
        _ => return Err("无效的投屏目标帧率".into()),
    };
    let (mut link, controls) = Link::start(phone, state, &resources)?;
    link.connect()?;
    link.stream(resources, controls, frame_rate)
}
fn main() {
    if let Err(error) = run() {
        event(3, &error.to_string());
        std::process::exit(1)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn local_only() {
        assert!(address("192.168.1.2:333").is_ok());
        for bad in [
            "localhost:333",
            "192.168.3.4:0",
            "9.8.7.6:5555",
            "10.0.0.1:2 -t",
        ] {
            assert!(address(bad).is_err())
        }
    }
    #[test]
    fn wire() {
        for c in [
            Input::Tap([0; 16]),
            Input::TouchDown([1; 16]),
            Input::TouchMove([2; 16]),
            Input::TouchUp([3; 16]),
            Input::CancelTouch,
            Input::Recents,
            Input::Back,
            Input::Wake,
            Input::Geometry,
            Input::KeyFrame,
            Input::Home,
            Input::Text("试试".into()),
        ] {
            let mut data = vec![];
            c.send(&mut data).unwrap();
            let mut encoded = vec![];
            Input::read(&mut &data[..])
                .unwrap()
                .send(&mut encoded)
                .unwrap();
            assert_eq!(encoded, data);
        }
    }
    #[test]
    fn coalesces_only_between_boundaries() {
        use Input::*;
        let (tx, rx) = sync_channel(32);
        for action in [
            TouchDown([0; 16]),
            TouchMove([1; 16]),
            TouchMove([2; 16]),
            TouchUp([3; 16]),
            Recents,
            TouchDown([4; 16]),
            TouchMove([5; 16]),
            CancelTouch,
            Geometry,
        ] {
            tx.send(action).unwrap();
        }
        drop(tx);
        let mut result = Vec::new();
        forward(rx, &mut result, &AtomicBool::new(false)).unwrap();
        let mut bytes = &result[..];
        for expected in [
            TouchDown([0; 16]),
            TouchMove([2; 16]),
            TouchUp([3; 16]),
            Recents,
            TouchDown([4; 16]),
            TouchMove([5; 16]),
            CancelTouch,
            Geometry,
        ] {
            assert_eq!(Input::read(&mut bytes).unwrap(), expected);
        }
        assert!(bytes.is_empty());
    }
    #[test]
    fn delayed_inputs_keep_their_order_and_payload() {
        use Input::*;
        let (tx, rx) = sync_channel(32);
        let mut expected = Vec::new();
        for event in [
            TouchDown([1; 16]),
            TouchMove([2; 16]),
            TouchUp([3; 16]),
            Back,
            Home,
            Recents,
            Back,
            Tap([4; 16]),
            Text("输入".into()),
            KeyFrame,
            Wake,
            Geometry,
        ] {
            event.send(&mut expected).unwrap();
            tx.send(event).unwrap();
        }
        thread::sleep(Duration::from_millis(650));
        drop(tx);
        let mut actual = Vec::new();
        forward(rx, &mut actual, &AtomicBool::new(false)).unwrap();
        assert_eq!(actual, expected);
    }
    #[test]
    fn closed_session_discards_buffered_input() {
        let (tx, rx) = sync_channel(2);
        tx.send(Input::TouchDown([1; 16])).unwrap();
        tx.send(Input::Home).unwrap();
        drop(tx);
        let mut actual = Vec::new();
        forward(rx, &mut actual, &AtomicBool::new(true)).unwrap();
        assert!(actual.is_empty());
    }
    #[test]
    fn rejects_partial() {
        for bad in [
            &[0, 0, 0, 0, 0][..],
            &[5, 0, 1, 0, 0],
            &[1, 0, 0, 0, 16],
            &[3, 0, 0, 0, 1, 2],
            &[7, 0, 0, 0, 0],
            &[2, 0, 0, 0, 28],
            &[11, 0, 0, 0, 0],
            &[12, 0, 0, 0, 16, 1, 2],
            &[13, 0, 0, 0, 17],
            &[14, 0, 0, 0, 1, 0],
        ] {
            assert!(Input::read(&mut &bad[..]).is_err())
        }
    }
}
