//! The HTTP task owns a Call until the last response frame or disconnect.
//! Only the app can reserve work, after reconciling it with local UI operations.
use super::{Error, ModelInfo, input::Generation, wire::Event};
use sha2::{Digest, Sha256};
use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
    time::Duration,
};
use subtle::ConstantTimeEq;
use tokio::sync::{Notify, mpsc, oneshot};
use tokio_util::sync::CancellationToken;

const QUEUE_LIMIT: usize = 4;
const PER_CLIENT: usize = 2;
const WAIT_LIMIT: Duration = Duration::from_secs(30);

#[derive(Clone)]
pub(super) struct Ticket {
    pub id: u64,
    pub client: u64,
    pub cancel: CancellationToken,
}

pub(super) struct Job {
    pub ticket: Ticket,
    pub generation: u64,
    pub input: Generation,
    pub output: mpsc::Sender<Event>,
}

impl Job {
    pub fn send(&self, event: Event) {
        if self.output.try_send(event).is_err() {
            // The socket disappeared or its bounded buffer is full. Never wait
            // for a reader while holding the exclusive native session.
            self.ticket.cancel.cancel();
        }
    }
}

struct Waiting {
    job: Job,
    ready: oneshot::Sender<()>,
}

#[derive(Default)]
struct State {
    clients: Vec<(u64, [u8; 32])>,
    model: Option<ModelInfo>,
    last_id: u64,
    last_client: Option<u64>,
    waiting: VecDeque<Waiting>,
    reserved: Option<Job>,
    active: Option<Ticket>,
}

impl State {
    fn cancel(&mut self, client: Option<u64>) {
        let matches = |t: &Ticket| client.is_none_or(|key| key == t.client);
        self.waiting.retain(|item| !matches(&item.job.ticket));
        if let Some(ticket) = self.active.as_ref().filter(|t| matches(t)) {
            ticket.cancel.cancel();
        }
    }
}

#[derive(Default)]
pub(crate) struct Hub {
    state: Mutex<State>,
    pub changed: Notify,
}

impl Hub {
    pub fn authorize(&self, id: u64, digest: [u8; 32]) {
        if id == super::FRITZ {
            return;
        }
        let mut state = self.state.lock().unwrap();
        state.clients.retain(|&(key, _)| key != id);
        state.clients.push((id, digest));
    }

    pub fn revoke(&self, id: Option<u64>) {
        let mut state = self.state.lock().unwrap();
        state
            .clients
            .retain(|&(key, _)| id.is_some_and(|id| id != key));
        if let Some(id) = id {
            state.cancel(Some(id));
        } else {
            // Turning off the TCP listener only revokes its own clients.
            state
                .waiting
                .retain(|item| item.job.ticket.client == super::FRITZ);
            if let Some(ticket) = &state.active
                && ticket.client != super::FRITZ
            {
                ticket.cancel.cancel();
            }
        }
        self.changed.notify_one();
    }

    pub fn authenticate(&self, secret: &[u8]) -> Option<u64> {
        let digest: [u8; 32] = Sha256::digest(secret).into();
        let state = self.state.lock().unwrap();
        state
            .clients
            .iter()
            .find_map(|(id, hash)| bool::from(hash.ct_eq(&digest)).then_some(*id))
    }

    pub fn publish(&self, model: Option<ModelInfo>) {
        let mut state = self.state.lock().unwrap();
        state.cancel(None);
        state.model = model;
        self.changed.notify_one();
    }

    // An idle refit keeps the same weights and generation. Publishing a new
    // model here would cancel requests that arrived during the resize.
    pub fn resize(&self, info: &mut ModelInfo, context: usize) {
        info.context = context;
        let mut state = self.state.lock().unwrap();
        if let Some(current) = &mut state.model
            && current.generation == info.generation
        {
            current.context = context;
        }
    }

    pub fn model(&self) -> Option<ModelInfo> {
        self.state.lock().unwrap().model.clone()
    }

    pub(super) fn submit(
        self: &Arc<Self>,
        client: u64,
        generation: u64,
        input: Generation,
    ) -> Result<Call, Error> {
        let mut state = self.state.lock().unwrap();
        // The body may have taken several seconds to arrive.
        if client != super::FRITZ && !state.clients.iter().any(|&(key, _)| key == client) {
            return Err(Error::unauthorized());
        }
        let model = state
            .model
            .as_ref()
            .filter(|m| m.generation == generation)
            .ok_or_else(Error::stopped)?;
        if model.id != input.model {
            return Err(Error::missing());
        }
        if model.format == "safetensors" && input.output_schema.is_some() {
            return Err(Error::bad(
                "Hancho does not support structured output for MLX models.",
            ));
        }
        if !model.tools && input.needs_tools() {
            return Err(Error::bad(
                "The loaded model has no supported tool template. Load a tool-capable model in Hancho.",
            ));
        }
        if state.waiting.len() >= QUEUE_LIMIT
            || state
                .waiting
                .iter()
                .filter(|w| w.job.ticket.client == client)
                .count()
                >= PER_CLIENT
        {
            return Err(Error::busy());
        }
        state.last_id += 1;
        let ticket = Ticket {
            id: state.last_id,
            client,
            cancel: CancellationToken::new(),
        };
        let (output, events) = mpsc::channel(32);
        let (ready, started) = oneshot::channel();
        state.waiting.push_back(Waiting {
            job: Job {
                ticket: ticket.clone(),
                generation,
                input,
                output,
            },
            ready,
        });
        self.changed.notify_one();
        Ok(Call {
            ticket,
            hub: self.clone(),
            started,
            events,
        })
    }

    pub fn depth(&self) -> usize {
        self.state.lock().unwrap().waiting.len()
    }

    pub fn interrupt(&self) {
        if let Some(ticket) = &self.state.lock().unwrap().active {
            ticket.cancel.cancel();
        }
    }

    pub(super) fn reserve(&self) -> Option<Ticket> {
        let mut state = self.state.lock().unwrap();
        if state.active.is_some() {
            return None;
        }
        // Prefer the oldest request from another client after each turn.
        while !state.waiting.is_empty() {
            let next = state
                .waiting
                .iter()
                .position(|w| Some(w.job.ticket.client) != state.last_client)
                .unwrap_or(0);
            let item = state.waiting.remove(next)?;
            if item.ready.send(()).is_err() {
                continue;
            }
            let ticket = item.job.ticket.clone();
            state.last_client = Some(ticket.client);
            state.active = Some(ticket.clone());
            state.reserved = Some(item.job);
            return Some(ticket);
        }
        None
    }

    pub(super) fn take(&self, id: u64) -> Option<Job> {
        let mut state = self.state.lock().unwrap();
        if state.active.as_ref()?.id != id {
            return None;
        }
        state.reserved.take()
    }

    pub fn finish(&self, id: u64) {
        let mut state = self.state.lock().unwrap();
        if state.active.as_ref().is_some_and(|t| t.id == id) {
            state.reserved = None;
            state.active = None;
        }
    }
}

pub(super) struct Call {
    pub ticket: Ticket,
    hub: Arc<Hub>,
    started: oneshot::Receiver<()>,
    events: mpsc::Receiver<Event>,
}

impl Call {
    pub async fn wait(&mut self) -> Result<(), Error> {
        tokio::time::timeout(WAIT_LIMIT, &mut self.started)
            .await
            .map_err(|_| Error::busy())?
            .map_err(|_| Error::stopped())
    }

    pub async fn next(&mut self) -> Event {
        tokio::select! {
            biased;
            _ = self.ticket.cancel.cancelled() => Event::Failed(Error::stopped()),
            event = self.events.recv() => event.unwrap_or_else(|| Event::Failed(Error::stopped())),
        }
    }
}

impl Drop for Call {
    fn drop(&mut self) {
        self.ticket.cancel.cancel();
        let mut state = self.hub.state.lock().unwrap();
        state
            .waiting
            .retain(|item| item.job.ticket.id != self.ticket.id);
        self.hub.changed.notify_one();
    }
}
