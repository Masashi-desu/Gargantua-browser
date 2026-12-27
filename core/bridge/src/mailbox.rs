use super::{Arc, Duration, MAX_FRAME, Mutex, Runtime, Status, lock};
use std::{
    collections::VecDeque,
    panic::{AssertUnwindSafe, catch_unwind},
    sync::Condvar,
    thread::{self, JoinHandle},
};

#[repr(i32)]
pub(super) enum Issue {
    Empty = 1,
    Invalid = -1,
    Closed = -2,
    Busy = -3,
    Incompatible = -4,
    Storage = -5,
    Failed = -6,
}

type Packet = (u64, Vec<u8>);
const CAPACITY: usize = 32;
#[derive(Default)]
struct Queue {
    // A timed-out caller may explicitly abandon the response to an in-flight
    // command. This never rolls back a transaction or reorders later replies.
    in_flight: Option<u64>,
    requests: VecDeque<Packet>,
    replies: VecDeque<Packet>,
    bytes: usize,
    stopped: bool,
}
#[derive(Default)]
struct State {
    queue: Mutex<Queue>,
    ready: Condvar,
}

pub(super) struct Channel {
    state: Arc<State>,
    thread: Mutex<Option<JoinHandle<()>>>,
}
impl Channel {
    pub fn start(mut runtime: Runtime) -> Status<Arc<Self>> {
        let state = Arc::new(State::default());
        let handle = state.clone();
        let worker = thread::Builder::new()
            .name("gargantua.core".into())
            .spawn(move || {
                let _ = catch_unwind(AssertUnwindSafe(|| handle.run(&mut runtime)));
                if let Ok(mut q) = handle.queue.lock() {
                    q.stopped = true;
                    handle.ready.notify_all();
                }
            })
            .map_err(|_| Issue::Failed)?;
        Ok(Arc::new(Self {
            state,
            thread: Mutex::new(Some(worker)),
        }))
    }
    pub fn submit(&self, ticket: u64, body: &[u8]) -> Status {
        let mut q = lock(&self.state.queue)?;
        if q.stopped {
            return Err(Issue::Closed);
        }
        if q.requests.len() + q.replies.len() + usize::from(q.in_flight.is_some()) >= CAPACITY
            || q.bytes + body.len() > MAX_FRAME * 2
        {
            return Err(Issue::Busy);
        }
        q.bytes += body.len();
        q.requests.push_back((ticket, body.to_vec()));
        self.state.ready.notify_all();
        Ok(())
    }
    pub fn cancel(&self, ticket: u64) -> Status {
        let mut q = lock(&self.state.queue)?;
        let (_, bytes) = take(&mut q.requests, ticket).ok_or(Issue::Busy)?;
        q.bytes -= bytes.len();
        Ok(())
    }
    pub fn abandon(&self, ticket: u64) -> Status {
        let mut q = lock(&self.state.queue)?;
        if q.stopped {
            return Err(Issue::Closed);
        }
        // Removal, publication and drain all hold the same lock. A reply
        // cannot leak into the next exchange even if the timeout races commit.
        if q.in_flight == Some(ticket) {
            q.in_flight = None;
        } else {
            let (_, bytes) = take(&mut q.requests, ticket)
                .or_else(|| take(&mut q.replies, ticket))
                .ok_or(Issue::Invalid)?;
            q.bytes -= bytes.len();
        }
        self.state.ready.notify_all();
        Ok(())
    }
    pub fn receive(&self, timeout: Duration) -> Status<Packet> {
        let q = lock(&self.state.queue)?;
        let (mut q, _) = self
            .state
            .ready
            .wait_timeout_while(q, timeout, |q| q.replies.is_empty() && !q.stopped)
            .map_err(|_| Issue::Failed)?;
        if q.stopped {
            return Err(Issue::Closed);
        }
        let (id, bytes) = q.replies.pop_front().ok_or(Issue::Empty)?;
        q.bytes -= bytes.len();
        self.state.ready.notify_all();
        Ok((id, bytes))
    }
    pub fn shutdown(&self) -> Status {
        {
            let mut q = lock(&self.state.queue)?;
            q.stopped = true;
            q.requests.clear();
            q.replies.clear();
            self.state.ready.notify_all();
        }
        if let Some(handle) = lock(&self.thread)?.take() {
            handle.join().map_err(|_| Issue::Failed)?
        }
        Ok(())
    }
}
fn take(queue: &mut VecDeque<Packet>, ticket: u64) -> Option<Packet> {
    let index = queue.iter().position(|(id, _)| *id == ticket)?;
    queue.remove(index)
}

impl State {
    fn run(&self, runtime: &mut Runtime) -> Status {
        loop {
            let (id, request) = {
                let mut q = self
                    .ready
                    .wait_while(lock(&self.queue)?, |q| {
                        !q.stopped
                            && (q.requests.is_empty()
                                || q.replies.iter().map(|(_, b)| b.len()).sum::<usize>()
                                    >= MAX_FRAME)
                    })
                    .map_err(|_| Issue::Failed)?;
                if q.stopped {
                    return Ok(());
                }
                let packet = q.requests.pop_front().ok_or(Issue::Failed)?;
                q.bytes -= packet.1.len();
                q.in_flight = Some(packet.0);
                packet
            };
            let reply = runtime.dispatch(&request);
            let mut q = lock(&self.queue)?;
            if q.stopped {
                return Ok(());
            }
            if q.in_flight.take() != Some(id) {
                continue;
            }
            q.bytes += reply.len();
            q.replies.push_back((id, reply));
            self.ready.notify_all();
        }
    }
}
