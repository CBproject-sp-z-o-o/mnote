//! One thread per document, which owns the engine.
//!
//! Everything reaches it through one ordered queue. Engine tasks (render results, timers) are
//! handled between commands, in bounded slices, so that input never waits behind them.

// Imports
use crate::capi::{MnoteModifier, MnotePenPhase, MnotePenSample, MnoteTool};
use crate::core::DocumentDelegate;
use crate::frame::{FrameCamera, FrameData, GroupData, MnoteCamera};
use crate::types::*;
use futures::channel::{mpsc, oneshot};
use futures::executor::block_on;
use futures::future::{Either, select};
use futures::{FutureExt, StreamExt};
use p2d::bounding_volume::Aabb;
use p2d::math::Vector2;
use rnote_compose::PenEvent;
use rnote_compose::penpath::Element;
use rnote_engine::camera::Camera;
use rnote_engine::document::DocumentConfig;
use rnote_engine::engine::{
    EngineConfig, EngineConfigShared, EngineSnapshot, EngineTask, EngineTaskReceiver, Presentation,
};
use rnote_engine::pens::PenMode as EnginePenMode;
use rnote_engine::pens::penholder::BacklogPolicy;
use rnote_engine::store::render_comp::VIEWPORT_EXTENTS_MARGIN_FACTOR;
use rnote_engine::{Engine, WidgetFlags};
use std::any::Any;
use std::collections::HashMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, Once, OnceLock, PoisonError, RwLock};
use std::thread::ThreadId;
use std::time::{Duration, Instant};
use tracing::error;

/// How long engine tasks may run before a frame and new input are looked at.
const TASK_SLICE: Duration = Duration::from_millis(2);
/// The most often frames are published for render results alone.
const TASK_FRAME_INTERVAL: Duration = Duration::from_millis(8);
/// The longest a frame waits for a flood of input.
/// Document coordinates and offsets a host may name, far beyond any real document.
pub(crate) const MAX_COORDINATE: f64 = 1e7;
/// Surface points: sizes and positions.
const MAX_SURFACE_SIZE: f64 = 16384.0;
const COMMAND_SLICE: Duration = Duration::from_millis(8);

pub(crate) type Job = Box<dyn FnOnce(&mut Session) + Send>;

enum Msg {
    Pen {
        seq: u64,
        /// The host camera at the time of the push.
        camera: Option<(MnoteCamera, u64)>,
        samples: Vec<MnotePenSample>,
    },
    Camera,
    Tick {
        seq: u64,
    },
    Run {
        seq: u64,
        job: Job,
    },
    Close,
}

struct Queue {
    seq: u64,
    tx: mpsc::UnboundedSender<Msg>,
}

impl Queue {
    /// Returns the command sequence number, or 0 if the engine is gone.
    fn send(&mut self, msg: impl FnOnce(u64) -> Msg) -> u64 {
        let seq = self.seq + 1;
        match self.tx.unbounded_send(msg(seq)) {
            Ok(()) => {
                self.seq = seq;
                seq
            }
            Err(_) => 0,
        }
    }
}

/// Larger pen pushes are queued in pieces of this size.
const PEN_CHUNK: usize = 4096;

#[derive(Default)]
struct HostCamera {
    latest: Option<(MnoteCamera, u64)>,
    seq: u64,
    wake_pending: bool,
}

/// What the rest of the process sees of a document.
pub(crate) struct DocShared {
    pub id: u64,
    queue: Mutex<Queue>,
    camera: Mutex<HostCamera>,
    frame: Mutex<Option<Arc<FrameData>>>,
    frame_announced: AtomicBool,
    ui: Mutex<Option<UiState>>,
    poisoned: OnceLock<String>,
    closed: AtomicBool,
    /// Signalled once the engine is dropped.
    done: Mutex<Option<std::sync::mpsc::Receiver<()>>>,
    thread: OnceLock<ThreadId>,
    /// Dropped on close, which lets the host end its event stream.
    delegate: Mutex<Option<Arc<dyn DocumentDelegate>>>,
}

impl std::fmt::Debug for DocShared {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DocShared").field("id", &self.id).finish()
    }
}

/// Nothing under these locks can be left half updated by a panic.
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

static REGISTRY: LazyLock<RwLock<HashMap<u64, Arc<DocShared>>>> = LazyLock::new(Default::default);

pub(crate) fn lookup(id: u64) -> Option<Arc<DocShared>> {
    REGISTRY
        .read()
        .unwrap_or_else(PoisonError::into_inner)
        .get(&id)
        .cloned()
}

fn panic_message(panic: &(dyn Any + Send)) -> String {
    panic
        .downcast_ref::<&str>()
        .map(|s| s.to_string())
        .or_else(|| panic.downcast_ref::<String>().cloned())
        .unwrap_or_else(|| "unknown panic".into())
}

/// Without a handler a panic in a rayon task aborts the process.
pub(crate) fn install_rayon_panic_handler() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let result = rayon::ThreadPoolBuilder::new()
            // The parsers of files run here. Room to spare beyond what `guard` lets through.
            .stack_size(8 << 20)
            .panic_handler(|panic| {
                let message = format!("a background task failed: {}", panic_message(&*panic));
                error!("{message}");
                let docs: Vec<_> = REGISTRY
                    .read()
                    .unwrap_or_else(PoisonError::into_inner)
                    .values()
                    .cloned()
                    .collect();
                for doc in docs {
                    doc.notify(|d| d.error(message.clone()));
                }
            })
            .build_global();
        if let Err(e) = result {
            error!("Could not install the rayon panic handler, Err: {e}");
        }
    });
}

/// The first stroke of a process pays for tens of milliseconds of one-time setup. Draw one on a
/// throwaway engine, in the background, before the user does.
pub(crate) fn prewarm() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        install_rayon_panic_handler();
        let spawned = std::thread::Builder::new()
            .name("mnote-prewarm".into())
            .stack_size(8 << 20)
            .spawn(|| {
                let _pool = AutoreleasePool::new();
                if catch_unwind(draw_throwaway_stroke).is_err() {
                    error!("Prewarming the engine panicked");
                }
            });
        if let Err(e) = spawned {
            error!("Could not start the prewarm thread, Err: {e}");
        }
    });
}

fn draw_throwaway_stroke() {
    rnote_engine::prewarm();
    let mut engine = Engine::default();
    let Some(mut tasks) = engine.take_engine_tasks_rx() else {
        return;
    };
    let _ = engine.install_config(&EngineConfigShared::from(EngineConfig::default()), None);
    let _ = engine.set_active(true);
    for i in 0..8 {
        let element = Element::new(Vector2::new(20.0 + f64::from(i) * 4.0, 20.0), 0.5);
        let modifier_keys = Default::default();
        let event = if i < 7 {
            PenEvent::Down {
                element,
                modifier_keys,
            }
        } else {
            PenEvent::Up {
                element,
                modifier_keys,
            }
        };
        let _ = engine.handle_pen_event(event, None, Instant::now());
    }
    let mut presentation = Presentation::default();
    engine.present(engine.camera.viewport(), &mut presentation);
    // Let the render tasks finish, they warm up the worker threads.
    let deadline = Instant::now() + Duration::from_secs(2);
    while !presentation.placeholders.is_empty() && Instant::now() < deadline {
        match tasks.recv().now_or_never() {
            Some(Some(task)) => {
                let _ = engine.handle_engine_task(task);
                engine.present(engine.camera.viewport(), &mut presentation);
            }
            _ => std::thread::sleep(Duration::from_millis(1)),
        }
    }
}

mod clock {
    use std::sync::LazyLock;
    use std::time::{Duration, Instant};

    unsafe extern "C" {
        fn clock_gettime_nsec_np(clock_id: u32) -> u64;
    }
    /// Seconds since boot without sleep, the clock of AppKit and UIKit event timestamps.
    const CLOCK_UPTIME_RAW: u32 = 8;

    static BASE: LazyLock<(Instant, f64)> = LazyLock::new(|| (Instant::now(), now()));

    pub(crate) fn now() -> f64 {
        // SAFETY: no preconditions.
        unsafe { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) as f64 * 1e-9 }
    }

    /// Event time to [Instant], through a base fixed for the life of the process.
    pub(crate) fn instant(time_s: f64) -> Instant {
        let (base, base_s) = *BASE;
        let offset = time_s - base_s;
        let duration = Duration::try_from_secs_f64(offset.abs()).unwrap_or_default();
        if offset >= 0.0 {
            base.checked_add(duration)
        } else {
            base.checked_sub(duration)
        }
        .unwrap_or(base)
    }
}

/// Objective-C objects made by CoreText on our threads must be released.
struct AutoreleasePool(*mut std::ffi::c_void);

#[link(name = "objc")]
unsafe extern "C" {
    fn objc_autoreleasePoolPush() -> *mut std::ffi::c_void;
    fn objc_autoreleasePoolPop(pool: *mut std::ffi::c_void);
}

impl AutoreleasePool {
    fn new() -> Self {
        // SAFETY: popped on drop, on the same thread.
        Self(unsafe { objc_autoreleasePoolPush() })
    }
}

impl Drop for AutoreleasePool {
    fn drop(&mut self) {
        // SAFETY: the pool was pushed by `new` on this thread.
        unsafe { objc_autoreleasePoolPop(self.0) }
    }
}

impl DocShared {
    fn notify(&self, f: impl FnOnce(&dyn DocumentDelegate)) {
        // Not locked during the call, it may close the document.
        let Some(delegate) = lock(&self.delegate).clone() else {
            return;
        };
        if catch_unwind(AssertUnwindSafe(|| f(&*delegate))).is_err() {
            error!("The document delegate panicked");
        }
    }

    fn accepts(&self) -> bool {
        !self.closed.load(Ordering::Acquire) && self.poisoned.get().is_none()
    }

    /// Why the document does not answer.
    pub(crate) fn gone(&self) -> MnoteError {
        match self.poisoned.get() {
            Some(message) => MnoteError::Poisoned {
                message: message.clone(),
            },
            None => MnoteError::Closed,
        }
    }

    fn send(&self, msg: impl FnOnce(u64) -> Msg) -> u64 {
        if !self.accepts() {
            return 0;
        }
        lock(&self.queue).send(msg)
    }

    pub(crate) fn post(&self, job: impl FnOnce(&mut Session) + Send + 'static) -> u64 {
        self.send(|seq| Msg::Run {
            seq,
            job: Box::new(job),
        })
    }

    /// Run on the engine thread, after everything posted before.
    pub(crate) async fn query<T: Send + 'static>(
        &self,
        job: impl FnOnce(&mut Session) -> T + Send + 'static,
    ) -> Result<T, MnoteError> {
        let (tx, rx) = oneshot::channel();
        self.post(move |session| {
            let _ = tx.send(job(session));
        });
        rx.await.map_err(|_| self.gone())
    }

    /// Queue the samples in pieces, so that frames can come in between. The queue stays locked,
    /// so that nothing else gets in between them.
    pub(crate) fn push_pen(&self, samples: &[MnotePenSample]) -> u64 {
        if !self.accepts() {
            return 0;
        }
        let camera = lock(&self.camera).latest;
        let mut queue = lock(&self.queue);
        samples.chunks(PEN_CHUNK).fold(0, |_, chunk| {
            queue.send(|seq| Msg::Pen {
                seq,
                camera,
                samples: chunk.to_vec(),
            })
        })
    }

    pub(crate) fn set_camera(&self, camera: MnoteCamera) -> u64 {
        let camera = bounded(camera);
        if !self.accepts() {
            return 0;
        }
        let mut host = lock(&self.camera);
        host.seq += 1;
        let seq = host.seq;
        host.latest = Some((camera, seq));
        if !std::mem::replace(&mut host.wake_pending, true) {
            // Still under the lock, so a pen push seeing this camera is queued after the wake.
            let _ = lock(&self.queue).tx.unbounded_send(Msg::Camera);
        }
        seq
    }

    pub(crate) fn tick(&self) -> u64 {
        self.send(|seq| Msg::Tick { seq })
    }

    pub(crate) fn acquire_frame(&self, last_seq: u64) -> Option<Arc<FrameData>> {
        // Before reading, so a frame published meanwhile is announced again.
        self.frame_announced.store(false, Ordering::Release);
        lock(&self.frame).clone().filter(|f| f.view.seq > last_seq)
    }

    pub(crate) fn ui_state(&self) -> Result<UiState, MnoteError> {
        if !self.accepts() {
            return Err(self.gone());
        }
        lock(&self.ui).clone().ok_or(MnoteError::Closed)
    }

    /// With `wait`, returns once the engine is dropped, whoever closed first.
    pub(crate) fn close(&self, wait: bool) {
        if !self.closed.swap(true, Ordering::AcqRel) {
            REGISTRY
                .write()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(&self.id);
            let _ = lock(&self.queue).tx.unbounded_send(Msg::Close);
        }
        // Closed from a delegate callback we are on the engine thread itself.
        if wait && self.thread.get() != Some(&std::thread::current().id()) {
            // Held while waiting, so that other callers wait here.
            let mut done = lock(&self.done);
            if done.as_ref().is_some_and(|done| done.recv().is_err()) {
                error!("The engine thread panicked");
            }
            *done = None;
        }
        lock(&self.frame).take();
        lock(&self.delegate).take();
    }
}

/// What a new engine thread starts from.
pub(crate) struct Setup {
    pub engine: EngineConfig,
    pub document: DocumentConfig,
    pub snapshot: Option<EngineSnapshot>,
    pub delegate: Option<Arc<dyn DocumentDelegate>>,
}

/// The work of one document. Returns whether its thread may serve another one.
type Work = Box<dyn FnOnce() -> bool + Send>;

/// Engine threads waiting for a document. They are reused because Pango keeps per-thread state
/// (its CoreText font map) which it never frees: a new thread per document would leak it.
static IDLE: Mutex<Vec<std::sync::mpsc::Sender<Work>>> = Mutex::new(Vec::new());
const IDLE_MAX: usize = 8;

fn run_on_engine_thread(mut work: Work) -> std::io::Result<()> {
    while let Some(idle) = { lock(&IDLE).pop() } {
        match idle.send(work) {
            Ok(()) => return Ok(()),
            Err(std::sync::mpsc::SendError(returned)) => work = returned,
        }
    }
    let (tx, rx) = std::sync::mpsc::channel::<Work>();
    std::thread::Builder::new()
        .name("mnote-engine".into())
        .stack_size(8 << 20)
        .spawn(move || {
            while work() {
                {
                    let mut idle = lock(&IDLE);
                    if idle.len() >= IDLE_MAX {
                        break;
                    }
                    idle.push(tx.clone());
                }
                match rx.recv() {
                    Ok(next) => work = next,
                    Err(_) => break,
                }
            }
        })?;
    Ok(())
}

pub(crate) fn spawn(setup: Setup) -> Result<Arc<DocShared>, MnoteError> {
    static NEXT_ID: AtomicU64 = AtomicU64::new(1);
    install_rayon_panic_handler();
    LazyLock::force(&REGISTRY);

    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let (tx, rx) = mpsc::unbounded();
    let shared = Arc::new(DocShared {
        id,
        queue: Mutex::new(Queue { seq: 0, tx }),
        camera: Mutex::default(),
        frame: Mutex::default(),
        frame_announced: AtomicBool::new(false),
        ui: Mutex::default(),
        poisoned: OnceLock::new(),
        closed: AtomicBool::new(false),
        done: Mutex::default(),
        thread: OnceLock::new(),
        delegate: Mutex::new(setup.delegate.clone()),
    });
    REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .insert(id, Arc::clone(&shared));

    let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(), String>>();
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    *lock(&shared.done) = Some(done_rx);
    let thread_shared = Arc::clone(&shared);
    run_on_engine_thread(Box::new(move || {
        let shared = thread_shared;
        let _ = shared.thread.set(std::thread::current().id());
        let _pool = AutoreleasePool::new();
        let start = catch_unwind(AssertUnwindSafe(|| {
            let (mut session, tasks) = Session::new(setup, Arc::clone(&shared));
            session.publish();
            (session, tasks)
        }));
        let reusable = match start {
            Ok((session, tasks)) => {
                let _ = ready_tx.send(Ok(()));
                run(session, rx, tasks);
                // Not after a panic, the thread's state is unknown then.
                shared.poisoned.get().is_none()
            }
            Err(panic) => {
                let _ = ready_tx.send(Err(panic_message(&*panic)));
                false
            }
        };
        let _ = done_tx.send(());
        reusable
    }))
    .map_err(|e| MnoteError::Failed {
        message: format!("could not start the engine thread: {e}"),
    })?;

    match ready_rx.recv() {
        Ok(Ok(())) => Ok(shared),
        result => {
            shared.close(true);
            Err(MnoteError::Load {
                message: match result {
                    Ok(Err(message)) => message,
                    _ => "the engine thread stopped".into(),
                },
            })
        }
    }
}

fn run(mut session: Session, mut rx: mpsc::UnboundedReceiver<Msg>, mut tasks: EngineTaskReceiver) {
    let shared = Arc::clone(&session.shared);
    let mut last_task_frame = Instant::now();
    // Warm the thread before the first command which may draw. Not at once, so that the first
    // frames of a new document are not delayed.
    let mut warmed = false;
    loop {
        // Wait for work. Commands are polled first.
        let (mut msg, mut task) = match block_on(select(rx.next(), tasks.recv())) {
            Either::Left((Some(msg), _)) => (Some(msg), None),
            // All senders gone.
            Either::Left((None, _)) | Either::Right((None, _)) => break,
            Either::Right((Some(task), _)) => (None, Some(task)),
        };
        let _pool = AutoreleasePool::new();

        // Input and commands first.
        let start = Instant::now();
        while let Some(next) = msg.take().or_else(|| rx.next().now_or_never().flatten()) {
            if !warmed && !matches!(next, Msg::Camera | Msg::Close) {
                session.guard(|_| rnote_engine::prewarm());
                warmed = true;
            }
            // A poisoned document runs nothing but still closes.
            if matches!(next, Msg::Close) {
                drop_guarded(session, tasks);
                return;
            }
            session.guard(|s| s.handle(next));
            if start.elapsed() >= COMMAND_SLICE {
                break;
            }
        }
        session.guard(Session::publish);

        // Then a bounded slice of engine tasks, interrupted by input.
        let start = Instant::now();
        let mut pending_tasks = false;
        while let Some(next) = task
            .take()
            .or_else(|| tasks.recv().now_or_never().flatten())
        {
            session.guard(|s| s.handle_task(next));
            if start.elapsed() >= TASK_SLICE {
                pending_tasks = true;
                break;
            }
        }
        if !pending_tasks || last_task_frame.elapsed() >= TASK_FRAME_INTERVAL {
            session.guard(Session::publish);
            last_task_frame = Instant::now();
        }
        // The host shows the document and everything in view is rendered: warm up now.
        if !warmed && session.host_seq > 0 && session.presentation.placeholders.is_empty() {
            session.guard(|_| rnote_engine::prewarm());
            warmed = true;
        }
    }
    drop(shared);
    drop_guarded(session, tasks);
}

fn drop_guarded(session: Session, tasks: EngineTaskReceiver) {
    let _pool = AutoreleasePool::new();
    if catch_unwind(AssertUnwindSafe(move || drop((session, tasks)))).is_err() {
        error!("Dropping the engine panicked");
    }
}

/// The state living on the engine thread.
pub(crate) struct Session {
    pub engine: Engine,
    pub config: EngineConfigShared,
    pub shared: Arc<DocShared>,
    pub content_revision: u64,
    active: bool,
    applied_command: u64,
    /// Time and position of the last good pen sample.
    last_sample: (f64, f64, f64),
    /// The last host camera applied.
    host_seq: u64,
    host_zoom: Option<f64>,
    camera_revision: u64,
    /// Offset and zoom as last seen, to notice the engine moving the view.
    known_view: (Vector2, f64),
    presentation: Presentation,
    /// Set when the host takes overlay groups: the converted content of the ones last shown.
    pub(crate) groups: Option<Vec<Arc<GroupData>>>,
    frame_seq: u64,
    pub(crate) dirty: bool,
    change: StateChange,
    /// A command ran, the host waits for its `applied_command`.
    report: bool,
    state_seq: u64,
}

/// The engine composes its zoom of two factors, which does not give back the exact number.
fn same(a: f64, b: f64) -> bool {
    (a - b).abs() <= 1e-9 * a.abs().max(b.abs()).max(1.0)
}

/// Keep a host's camera within what the engine can work with.
fn bounded(c: MnoteCamera) -> MnoteCamera {
    let zoom = c.zoom.clamp(Camera::ZOOM_MIN, Camera::ZOOM_MAX);
    // In surface coordinates, so that what is drawn there stays within the drawable range.
    let max_offset = MAX_COORDINATE * zoom - 2.0 * MAX_SURFACE_SIZE;
    MnoteCamera {
        offset_x: c.offset_x.clamp(-max_offset, max_offset),
        offset_y: c.offset_y.clamp(-max_offset, max_offset),
        zoom,
        // Zero or less keeps the engine's.
        scale_factor: c.scale_factor.min(8.0),
        width: c.width.clamp(1.0, MAX_SURFACE_SIZE),
        height: c.height.clamp(1.0, MAX_SURFACE_SIZE),
    }
}

/// Make samples safe for the engine: `last` is the previous good time and position. A bad
/// position drops a move or hover, but never a down, up or cancel.
fn sanitise(samples: &mut Vec<MnotePenSample>, last: &mut (f64, f64, f64)) {
    let good = |s: &MnotePenSample| s.x.is_finite() && s.y.is_finite();
    let next_good: Option<(f64, f64)> = samples.iter().find(|s| good(s)).map(|s| (s.x, s.y));
    samples.retain_mut(|s| {
        if !s.time_s.is_finite() {
            s.time_s = last.0;
        }
        if !good(s) {
            if s.phase == MnotePenPhase::Move as u8 || s.phase == MnotePenPhase::Hover as u8 {
                return false;
            }
            (s.x, s.y) = match s.phase {
                p if p == MnotePenPhase::Down as u8 => next_good.unwrap_or((last.1, last.2)),
                _ => (last.1, last.2),
            };
        }
        s.x = s.x.clamp(-MAX_SURFACE_SIZE, MAX_SURFACE_SIZE);
        s.y = s.y.clamp(-MAX_SURFACE_SIZE, MAX_SURFACE_SIZE);
        if !s.pressure.is_finite() {
            s.pressure = Element::PRESSURE_DEFAULT;
        }
        *last = (s.time_s, s.x, s.y);
        true
    });
}

fn view_of(camera: &Camera) -> (Vector2, f64) {
    (camera.offset(), camera.total_zoom())
}

impl Session {
    fn new(setup: Setup, shared: Arc<DocShared>) -> (Self, EngineTaskReceiver) {
        let mut engine = Engine::default();
        let tasks = engine
            .take_engine_tasks_rx()
            .expect("a new engine has its receiver");
        let config = EngineConfigShared::from(setup.engine);
        let _ = engine.install_config(&config, None);
        let opened = setup.snapshot.is_some();
        match setup.snapshot {
            Some(snapshot) => {
                let _ = engine.load_snapshot(snapshot);
            }
            None => {
                engine.document.config = setup.document;
                engine.document.width = engine.document.config.format.width();
                engine.document.height = engine.document.config.format.height();
                let _ = engine.doc_resize_to_fit_content();
                let _ = engine.return_to_origin(None);
            }
        }
        let _ = engine.reinstall_pen_current_style();
        let _ = engine.update_rendering_current_viewport();
        let session = Self {
            known_view: view_of(&engine.camera),
            engine,
            config,
            shared,
            content_revision: 0,
            active: true,
            applied_command: 0,
            last_sample: (0.0, 0.0, 0.0),
            host_seq: 0,
            host_zoom: None,
            // An opened file brings its own view.
            camera_revision: opened as u64,
            presentation: Presentation::default(),
            groups: None,
            frame_seq: 0,
            dirty: true,
            change: StateChange::default(),
            report: true,
            state_seq: 0,
        };
        (session, tasks)
    }

    /// Run unless the document is poisoned, and poison it on panic.
    fn guard<R>(&mut self, f: impl FnOnce(&mut Self) -> R) -> Option<R>
    where
        R: 'static,
    {
        if self.shared.poisoned.get().is_some() {
            return None;
        }
        match catch_unwind(AssertUnwindSafe(|| f(self))) {
            Ok(r) => Some(r),
            Err(panic) => {
                let message = panic_message(&*panic);
                error!("The engine panicked: {message}");
                let _ = self.shared.poisoned.set(message.clone());
                self.shared.notify(|d| d.poisoned(message));
                None
            }
        }
    }

    fn handle(&mut self, msg: Msg) {
        match msg {
            Msg::Pen {
                seq,
                camera,
                samples,
            } => {
                self.pen(camera, samples);
                self.applied_command = seq;
            }
            Msg::Camera => {
                let latest = {
                    let mut host = lock(&self.shared.camera);
                    host.wake_pending = false;
                    host.latest
                };
                if let Some((camera, seq)) = latest {
                    self.apply_camera(camera, seq);
                }
            }
            Msg::Tick { seq } => {
                if self.engine.animation.process_frame() {
                    self.engine.handle_animation_frame();
                    self.dirty = true;
                }
                self.applied_command = seq;
                self.check_view();
            }
            Msg::Run { seq, job } => {
                self.applied_command = seq;
                self.report = true;
                job(self);
                self.check_view();
            }
            // Handled by `run`.
            Msg::Close => {}
        }
    }

    fn handle_task(&mut self, task: EngineTask) {
        let zoomed = matches!(task, EngineTask::Zoom(_));
        if matches!(task, EngineTask::RenderingFailed { .. }) {
            self.shared
                .notify(|d| d.error("a stroke could not be rendered".into()));
        }
        let (flags, _quit) = self.engine.handle_engine_task(task);
        self.apply(flags);
        // A zoom task which was already queued when the host zoomed again restores the older zoom.
        if zoomed
            && let Some(zoom) = self.host_zoom
            && !same(zoom, self.engine.camera.total_zoom())
        {
            let flags = self.engine.zoom_w_timeout(zoom);
            self.apply(flags);
            self.known_view = view_of(&self.engine.camera);
        }
        self.check_view();
    }

    /// Take note of what the engine asks of the interface.
    pub(crate) fn apply(&mut self, flags: WidgetFlags) {
        self.dirty |= flags.redraw
            || flags.resize
            || flags.view_modified
            || flags.zoomed
            || flags.zoomed_temporarily;
        if flags.store_modified {
            self.content_revision += 1;
        }
        let c = &mut self.change;
        c.refresh_ui |= flags.refresh_ui;
        c.store_modified |= flags.store_modified;
        c.view_modified |= flags.view_modified;
        c.resized |= flags.resize;
        c.zoomed |= flags.zoomed;
        c.deselect_color_setters |= flags.deselect_color_setters;
    }

    fn check_view(&mut self) {
        let view = view_of(&self.engine.camera);
        let (offset, zoom) = self.known_view;
        if !(same(view.0[0], offset[0]) && same(view.0[1], offset[1]) && same(view.1, zoom)) {
            self.known_view = view;
            self.camera_revision += 1;
            self.host_zoom = None;
            self.dirty = true;
        }
    }

    fn apply_camera(&mut self, camera: MnoteCamera, seq: u64) {
        if seq <= self.host_seq {
            return;
        }
        let first = self.host_seq == 0;
        self.host_seq = seq;
        let mut flags = WidgetFlags::default();

        if camera.scale_factor > 0.0 && camera.scale_factor != self.engine.camera.scale_factor() {
            flags |= self.engine.set_scale_factor(camera.scale_factor);
        }
        let size = Vector2::new(camera.width.max(1.0), camera.height.max(1.0));
        if size != self.engine.camera.size() {
            flags |= self.engine.camera_set_size(size);
        }
        let zoom = camera.zoom.clamp(Camera::ZOOM_MIN, Camera::ZOOM_MAX);
        // The engine's safe zoom: temporary at once, rendered after a timeout. Only on a real
        // change, every call restarts the timeout.
        let changed = !same(zoom, self.engine.camera.total_zoom());
        if first {
            if changed {
                let (f, _) = self.engine.handle_engine_task(EngineTask::Zoom(zoom));
                flags |= f;
            }
        } else if changed {
            flags |= self.engine.zoom_w_timeout(zoom);
        }
        self.host_zoom = Some(zoom);
        flags |= self
            .engine
            .camera_set_offset_expand(Vector2::new(camera.offset_x, camera.offset_y));
        flags |= self.engine.update_rendering_current_viewport();

        self.apply(flags);
        // Moving the view is the host's doing, no news for the interface.
        self.change.view_modified = false;
        self.change.zoomed = false;
        self.change.resized = false;
        self.known_view = view_of(&self.engine.camera);
        self.dirty = true;
    }

    fn pen(&mut self, camera: Option<(MnoteCamera, u64)>, mut samples: Vec<MnotePenSample>) {
        sanitise(&mut samples, &mut self.last_sample);
        let samples = &samples;
        if let Some((camera, seq)) = camera {
            self.apply_camera(camera, seq);
        }
        // Surface points are converted with the camera the user was looking at.
        let (offset, zoom) = match camera {
            Some((c, _)) => (
                Vector2::new(c.offset_x, c.offset_y),
                c.zoom.clamp(Camera::ZOOM_MIN, Camera::ZOOM_MAX),
            ),
            None => view_of(&self.engine.camera),
        };

        for i in kept_samples(samples, self.engine.penholder.backlog_policy()) {
            let s = &samples[i];
            let pos = (Vector2::new(s.x, s.y) + offset) / zoom;
            let (pressure, mode) = match s.tool {
                t if t == MnoteTool::Pen as u8 => (s.pressure, Some(EnginePenMode::Pen)),
                t if t == MnoteTool::Eraser as u8 => (s.pressure, Some(EnginePenMode::Eraser)),
                _ => (Element::PRESSURE_DEFAULT, None),
            };
            let element = Element::new(pos, pressure.clamp(0.0, 1.0));
            let m = s.modifiers;
            let modifier_keys = KeyModifiers {
                shift: m & MnoteModifier::Shift as u8 != 0,
                ctrl: m & MnoteModifier::Ctrl as u8 != 0,
                alt: m & MnoteModifier::Alt as u8 != 0,
            }
            .to_engine();
            let event = match s.phase {
                p if p == MnotePenPhase::Down as u8 || p == MnotePenPhase::Move as u8 => {
                    PenEvent::Down {
                        element,
                        modifier_keys,
                    }
                }
                p if p == MnotePenPhase::Up as u8 => PenEvent::Up {
                    element,
                    modifier_keys,
                },
                p if p == MnotePenPhase::Hover as u8 => PenEvent::Proximity {
                    element,
                    modifier_keys,
                },
                p if p == MnotePenPhase::Cancel as u8 => PenEvent::Cancel,
                _ => continue,
            };
            let (_, flags) = self
                .engine
                .handle_pen_event(event, mode, clock::instant(s.time_s));
            self.apply(flags);
        }
        self.check_view();
    }

    pub(crate) fn discard_input(&mut self) {
        let mut flags = self.engine.discard_current_input();
        // The part of the stroke which was already there may have been saved by now.
        flags.store_modified |= flags.redraw;
        self.apply(flags);
        self.check_view();
    }

    fn ui_state_now(&self) -> UiState {
        let engine = &self.engine;
        let mode_state = engine.penholder.pen_mode_state();
        let document = &engine.document;
        UiState {
            seq: self.state_seq,
            applied_command: self.applied_command,
            content_revision: self.content_revision,
            can_undo: engine.can_undo(),
            can_redo: engine.can_redo(),
            pen_style: mode_state.style(&self.config.read().pens_config).into(),
            pen_style_override: mode_state.style_override().map(Into::into),
            pen_mode: match mode_state.pen_mode() {
                EnginePenMode::Pen => PenMode::Pen,
                EnginePenMode::Eraser => PenMode::Eraser,
            },
            handling_text_input: engine.penholder.is_handling_text_input(),
            has_selection: !engine.nothing_selected(),
            layout: document.config.layout.into(),
            document_bounds: doc_rect(document.bounds()),
            format_width: document.config.format.width(),
            format_height: document.config.format.height(),
        }
    }

    /// Publish a new frame and state, as far as anything changed.
    pub(crate) fn publish(&mut self) {
        self.publish_state();
        if self.dirty && self.active {
            self.publish_frame();
        }
    }

    pub(crate) fn publish_state(&mut self) {
        let report = std::mem::take(&mut self.report);
        let change = std::mem::take(&mut self.change);
        let mut state = self.ui_state_now();
        let changed = {
            let last = lock(&self.shared.ui);
            last.as_ref().is_none_or(|last| {
                let mut same = last.clone();
                same.seq = state.seq;
                same.applied_command = state.applied_command;
                same != state
            })
        };
        if !(changed || report || change != StateChange::default()) {
            return;
        }
        self.state_seq += 1;
        state.seq = self.state_seq;
        *lock(&self.shared.ui) = Some(state.clone());
        self.shared.notify(|d| d.state_changed(change, state));
    }

    fn publish_frame(&mut self) {
        self.dirty = false;
        let camera = &self.engine.camera;
        let viewport = camera.viewport();
        let margin = viewport.extents() * VIEWPORT_EXTENTS_MARGIN_FACTOR;
        self.engine.present(
            Aabb::new(viewport.mins - margin, viewport.maxs + margin),
            &mut self.presentation,
        );
        let camera = &self.engine.camera;
        let (min, max) = self.engine.camera_surface_mins_maxs();
        let size = camera.size();
        let frame_camera = FrameCamera {
            camera: MnoteCamera {
                offset_x: camera.offset()[0],
                offset_y: camera.offset()[1],
                zoom: camera.total_zoom(),
                scale_factor: camera.scale_factor(),
                width: size[0],
                height: size[1],
            },
            revision: self.camera_revision,
            host_seq: self.host_seq,
            offset_min: [min[0], min[1]],
            offset_max: [
                (max[0] - size[0]).max(min[0]),
                (max[1] - size[1]).max(min[1]),
            ],
        };
        self.frame_seq += 1;
        let frame = FrameData::new(
            self.frame_seq,
            self.applied_command,
            frame_camera,
            self.engine.animation.frame_in_flight(),
            &mut self.presentation,
            self.groups.as_mut(),
        );
        // The old frame is dropped after the lock is released.
        let old = lock(&self.shared.frame).replace(Arc::new(frame));
        drop(old);
        if !self.shared.frame_announced.swap(true, Ordering::AcqRel) {
            self.shared.notify(|d| d.frame_ready());
        }
    }

    pub(crate) fn set_active(&mut self, active: bool) {
        self.active = active;
        let flags = self.engine.set_active(active);
        self.apply(flags);
    }
}

pub(crate) fn doc_rect(b: Aabb) -> DocRect {
    DocRect {
        x: b.mins[0],
        y: b.mins[1],
        width: b.maxs[0] - b.mins[0],
        height: b.maxs[1] - b.mins[1],
    }
}

/// The samples to process, applying the engine's backlog policy like rnote's input handling:
/// the last one always passes, earlier moves only with enough time between them.
/// Down, up and cancel are never dropped.
fn kept_samples(samples: &[MnotePenSample], policy: BacklogPolicy) -> Vec<usize> {
    let mut kept = Vec::with_capacity(samples.len());
    let mut next_time = f64::INFINITY;
    for (i, s) in samples.iter().enumerate().rev() {
        let thinnable =
            s.phase == MnotePenPhase::Move as u8 || s.phase == MnotePenPhase::Hover as u8;
        let keep = !thinnable
            || i + 1 == samples.len()
            || match policy {
                BacklogPolicy::NoLimit => true,
                // Event times are floating point seconds, allow for rounding.
                BacklogPolicy::Limit(limit) => next_time - s.time_s >= limit.as_secs_f64() - 1e-6,
                BacklogPolicy::Disable => false,
            };
        if keep {
            kept.push(i);
            next_time = s.time_s;
        }
    }
    kept.reverse();
    kept
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(phase: MnotePenPhase, ms: u32) -> MnotePenSample {
        MnotePenSample {
            time_s: 100.0 + f64::from(ms) / 1000.0,
            x: 0.0,
            y: 0.0,
            pressure: 0.5,
            tilt_x: 0.0,
            tilt_y: 0.0,
            phase: phase as u8,
            tool: MnoteTool::Pen as u8,
            modifiers: 0,
        }
    }

    #[test]
    fn backlog_never_drops_down_or_up() {
        use MnotePenPhase::{Down, Move, Up};
        let batch = [
            sample(Down, 0),
            sample(Move, 1),
            sample(Move, 2),
            sample(Move, 5),
            sample(Move, 9),
            sample(Up, 10),
        ];
        let limit = BacklogPolicy::Limit(Duration::from_millis(4));
        // 9 ms is too close to the up, 5 ms and 1 ms are 4 ms or more apart from their successor.
        assert_eq!(kept_samples(&batch, limit), [0, 1, 3, 5]);
        assert_eq!(kept_samples(&batch, BacklogPolicy::Disable), [0, 5]);
        assert_eq!(kept_samples(&batch, BacklogPolicy::NoLimit).len(), 6);
        assert_eq!(kept_samples(&batch[1..3], BacklogPolicy::Disable), [1]);
    }
}
