//! Pipe protocol and ordered delivery of input to the Java bridge.
use std::{
    io::{self, Read, Write},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::{Receiver, RecvTimeoutError},
    },
    time::Duration,
};

#[derive(Debug, PartialEq)]
pub(super) enum Input {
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
    pub(super) fn read(input: &mut impl Read) -> io::Result<Self> {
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
pub(super) type Controls = Receiver<Input>;

// Keep the most recent of adjacent moves. Never merge across a release, a new
// contact, a geometry change, or a discrete command.
pub(super) fn forward(
    controls: Controls,
    mut out: impl Write,
    closed: &AtomicBool,
) -> io::Result<()> {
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::mpsc::sync_channel, thread};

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
