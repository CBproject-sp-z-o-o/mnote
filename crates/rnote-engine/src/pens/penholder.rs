// Imports
use super::PenCheckpoint;
use super::penmode::PenModeState;
use super::shortcuts::ShortcutMode;
use super::{
    Brush, Eraser, Pen, PenBehaviour, PenMode, PenStyle, Selector, Shaper, Tools, Typewriter,
};
use crate::DrawableOnDoc;
use crate::camera::NudgeDirection;
use crate::engine::{EngineView, EngineViewMut};
use crate::pens::shortcuts::ShortcutAction;
use crate::store::{DocumentGeometry, StoreCheckpoint, StrokeKey};
use crate::widgetflags::WidgetFlags;
use futures::channel::oneshot;
use p2d::bounding_volume::Aabb;
use p2d::math::Vector2;
use piet::RenderContext;
use rnote_compose::eventresult::EventPropagation;
use rnote_compose::penevent::{KeyboardKey, ModifierKey, PenEvent, PenProgress, ShortcutKey};
use rnote_compose::penpath::Element;
use serde::{Deserialize, Serialize};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename = "backlog_policy")]
pub enum BacklogPolicy {
    #[serde(rename = "no_limit")]
    NoLimit,
    #[serde(rename = "limit")]
    Limit(Duration),
    #[serde(rename = "disable")]
    Disable,
}

/// The Penholder holds the pens and related state and handles pen events.
#[derive(Debug, Serialize, Deserialize)]
#[serde(default, rename = "penholder")]
pub struct PenHolder {
    #[serde(rename = "pen_mode_state")]
    pen_mode_state: PenModeState,
    /// The policy for the retrieval of input event backlogs.
    #[serde(rename = "backlog_policy")]
    backlog_policy: BacklogPolicy,
    #[serde(skip)]
    current_pen: Pen,
    #[serde(skip)]
    progress: PenProgress,
    #[serde(skip)]
    toggle_pen_style: Option<PenStyle>,
    #[serde(skip)]
    prev_shortcut_key: Option<ShortcutKey>,
    /// Set while the pen touches: from pen down until pen up, cancel or hovering.
    #[serde(skip)]
    input_checkpoint: Option<InputCheckpoint>,
    /// The stroke that was being drawn when the pen was reinstalled, for example by a paste.
    #[serde(skip)]
    interrupted_stroke: Option<StrokeKey>,
}

#[derive(Debug)]
struct InputCheckpoint {
    store: StoreCheckpoint,
    document: DocumentGeometry,
    camera_offset: Vector2,
    /// Where the pen itself left the camera. Anything else was moved by the user.
    camera_offset_by_pen: Vector2,
    pen: PenCheckpoint,
    progress: PenProgress,
    /// Where the pen last touched.
    last_contact: Element,
}

impl Default for PenHolder {
    fn default() -> Self {
        Self {
            pen_mode_state: PenModeState::default(),
            backlog_policy: BacklogPolicy::NoLimit,

            current_pen: Pen::default(),
            progress: PenProgress::Idle,
            toggle_pen_style: None,
            prev_shortcut_key: None,
            input_checkpoint: None,
            interrupted_stroke: None,
        }
    }
}

impl PenHolder {
    /// Get the current pen mode state.
    pub fn pen_mode_state(&self) -> PenModeState {
        self.pen_mode_state.clone()
    }

    /// Replace the pen mode state.
    pub fn set_pen_mode_state(&mut self, pen_mode_state: PenModeState) {
        self.pen_mode_state = pen_mode_state;
    }

    pub fn backlog_policy(&self) -> BacklogPolicy {
        self.backlog_policy
    }

    /// Get the style without the temporary override.
    pub fn current_pen_style(&self, engine_view: &EngineView) -> PenStyle {
        self.pen_mode_state.style(&engine_view.config.pens_config)
    }

    /// Get the current style, or the override if it is set.
    pub fn current_pen_style_w_override(&self, engine_view: &EngineView) -> PenStyle {
        self.pen_mode_state
            .current_style_w_override(&engine_view.config.pens_config)
    }

    /// The current pen progress.
    pub fn current_pen_progress(&self) -> PenProgress {
        self.progress
    }

    /// Whether the currently selected pen is handling text input.
    pub fn is_handling_text_input(&self) -> bool {
        match &self.current_pen {
            Pen::Typewriter(t) => t.is_handling_text_input(),
            _ => false,
        }
    }

    pub fn current_pen_ref(&mut self) -> &Pen {
        &self.current_pen
    }

    pub fn current_pen_mut(&mut self) -> &mut Pen {
        &mut self.current_pen
    }

    /// Change the pen style.
    pub fn change_style(
        &mut self,
        new_style: PenStyle,
        engine_view: &mut EngineViewMut,
    ) -> WidgetFlags {
        let widget_flags = self.change_style_int(new_style, engine_view);
        // When the style is changed externally, the toggle mode / internal states are reset
        self.toggle_pen_style = None;
        self.prev_shortcut_key = None;

        widget_flags
    }

    /// Change the style override.
    pub fn change_style_override(
        &mut self,
        new_style_override: Option<PenStyle>,
        engine_view: &mut EngineViewMut,
    ) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if self.pen_mode_state.style_override() != new_style_override {
            // Deselecting when changing the style override
            let all_strokes = engine_view.store.selection_keys_as_rendered();
            engine_view.store.set_selected_keys(&all_strokes, false);

            self.pen_mode_state.set_style_override(new_style_override);
            widget_flags |= self.reinstall_pen_current_style(engine_view);
            widget_flags.refresh_ui = true;
        }

        widget_flags
    }

    /// Change the pen mode (pen, eraser, etc.).
    ///
    /// Relevant for stylus input.
    pub fn change_pen_mode(
        &mut self,
        new_pen_mode: PenMode,
        engine_view: &mut EngineViewMut,
    ) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if self.pen_mode_state.pen_mode() != new_pen_mode {
            self.pen_mode_state.set_pen_mode(new_pen_mode);
            widget_flags |= self.reinstall_pen_current_style(engine_view);
            widget_flags.refresh_ui = true;
        }

        widget_flags
    }

    pub fn current_pen_update_state(&mut self, engine_view: &mut EngineViewMut) -> WidgetFlags {
        self.current_pen.update_state(engine_view)
    }

    /// Reinstall the pen for the current style.
    pub fn reinstall_pen_current_style(&mut self, engine_view: &mut EngineViewMut) -> WidgetFlags {
        // Cancel finishes the stroke being drawn. Remember it, in case it gets discarded.
        if self.input_checkpoint.take().is_some()
            && let Pen::Brush(brush) = &self.current_pen
        {
            self.interrupted_stroke = brush.stroke_in_progress();
        }

        // first cancel the current pen
        let (_, mut widget_flags) =
            self.current_pen
                .handle_event(PenEvent::Cancel, Instant::now(), engine_view);

        // then reinstall a new pen instance
        let mut new_pen = new_pen(self.current_pen_style_w_override(&engine_view.as_im()));
        widget_flags |= new_pen.init(&engine_view.as_im()) | new_pen.update_state(engine_view);
        self.current_pen = new_pen;
        widget_flags |= self.handle_changed_pen_style(engine_view);
        self.progress = PenProgress::Idle;

        // Report the current text input state.
        widget_flags.enable_text_input = Some(self.is_handling_text_input());

        widget_flags
    }

    pub fn deinit_current_pen(&mut self) -> WidgetFlags {
        self.current_pen_mut().deinit()
    }

    /// Handle a pen event.
    pub fn handle_pen_event(
        &mut self,
        event: PenEvent,
        pen_mode: Option<PenMode>,
        now: Instant,
        engine_view: &mut EngineViewMut,
    ) -> (EventPropagation, WidgetFlags) {
        let mut widget_flags = WidgetFlags::default();

        if let Some(pen_mode) = pen_mode {
            widget_flags |= self.change_pen_mode(pen_mode, engine_view);
        }

        widget_flags |= self.track_input(&event, now, engine_view);

        // Handle the event with the current pen
        let (mut event_result, wf) = self
            .current_pen
            .handle_event(event.clone(), now, engine_view);
        widget_flags |= wf | self.handle_pen_progress(event_result.progress, engine_view);

        if !event_result.handled {
            let (propagate, wf) = self.handle_pen_event_global(event, now, engine_view);
            event_result.propagate |= propagate;
            widget_flags |= wf;
        }

        if let Some(checkpoint) = &mut self.input_checkpoint {
            checkpoint.camera_offset_by_pen = engine_view.camera.offset();
        }

        // Report the current text input state.
        widget_flags.enable_text_input = Some(self.is_handling_text_input());

        // Always redraw after handling a pen event.
        //
        // This is also needed because pens might have claimed/requested an animation frame.
        widget_flags.redraw = true;

        (event_result.propagate, widget_flags)
    }

    /// Keep what is needed to discard the input in progress.
    ///
    /// An input ends with pen up, cancel, or with the pen seen hovering, as then it was lifted.
    fn track_input(
        &mut self,
        event: &PenEvent,
        now: Instant,
        engine_view: &mut EngineViewMut,
    ) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        match event {
            PenEvent::Down { element, .. } => {
                if let Some(checkpoint) = &mut self.input_checkpoint {
                    checkpoint.last_contact = *element;
                } else {
                    let camera_offset = engine_view.camera.offset();
                    self.interrupted_stroke = None;
                    self.input_checkpoint = Some(InputCheckpoint {
                        store: engine_view.store.checkpoint(),
                        document: DocumentGeometry::from(&*engine_view.document),
                        camera_offset,
                        camera_offset_by_pen: camera_offset,
                        pen: self.current_pen.checkpoint(),
                        progress: self.progress,
                        last_contact: *element,
                    });
                }
            }
            PenEvent::Up { .. } | PenEvent::Cancel => {
                self.input_checkpoint = None;
                self.interrupted_stroke = None;
            }
            PenEvent::Proximity { modifier_keys, .. } => {
                self.interrupted_stroke = None;
                // These pens would otherwise keep the input open and record it some time later.
                // Finish it where the pen last touched, not where it hovers now.
                if let Some(checkpoint) = self.input_checkpoint.take()
                    && matches!(
                        self.current_pen,
                        Pen::Brush(_) | Pen::Eraser(_) | Pen::Tools(_)
                    )
                {
                    let up = PenEvent::Up {
                        element: checkpoint.last_contact,
                        modifier_keys: modifier_keys.clone(),
                    };
                    let (event_result, wf) = self.current_pen.handle_event(up, now, engine_view);
                    widget_flags |=
                        wf | self.handle_pen_progress(event_result.progress, engine_view);
                }
            }
            PenEvent::KeyPressed { .. } | PenEvent::Text { .. } => {}
        }

        widget_flags
    }

    /// Undo what the pen input since the last pen down did. See [crate::Engine::discard_current_input].
    pub(crate) fn discard_current_input(&mut self, engine_view: &mut EngineViewMut) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();
        let Some(checkpoint) = self.input_checkpoint.take() else {
            if let Some(key) = self.interrupted_stroke.take() {
                widget_flags |= self.purge_stroke(key, engine_view);
            }
            return widget_flags;
        };

        // Something else was recorded or undone during the input: that stays. Only the stroke being
        // drawn is removed and the pen reset.
        if !engine_view.store.checkpoint_is_current(&checkpoint.store) {
            if let Pen::Brush(brush) = &mut self.current_pen
                && let Some(key) = brush.stroke_in_progress()
            {
                *brush = Default::default();
                widget_flags |= self.purge_stroke(key, engine_view);
            }
            widget_flags |= self.reinstall_pen_current_style(engine_view);
            widget_flags.redraw = true;
            return widget_flags;
        }

        engine_view.store.restore_checkpoint(checkpoint.store);
        self.current_pen.restore(checkpoint.pen);
        self.progress = checkpoint.progress;

        let geometry = checkpoint.document;
        let document = &mut *engine_view.document;
        if geometry.layout == document.config.layout
            && geometry.format_size == document.config.format.size()
            && geometry != DocumentGeometry::from(&*document)
        {
            document.x = geometry.x;
            document.y = geometry.y;
            document.width = geometry.width;
            document.height = geometry.height;
            widget_flags.resize = true;
        }
        if engine_view.camera.offset() == checkpoint.camera_offset_by_pen
            && checkpoint.camera_offset_by_pen != checkpoint.camera_offset
        {
            engine_view.camera.restore_offset(checkpoint.camera_offset);
            widget_flags.view_modified = true;
        }

        widget_flags |= self.current_pen.update_state(engine_view);
        engine_view.store.regenerate_rendering_in_viewport_threaded(
            engine_view.tasks_tx.clone(),
            false,
            engine_view.camera.viewport(),
            engine_view.camera.image_scale(),
        );

        widget_flags.enable_text_input = Some(self.is_handling_text_input());
        widget_flags.redraw = true;
        widget_flags
    }

    /// Remove a stroke that was never meant to be there, also from the undo history.
    fn purge_stroke(&mut self, key: StrokeKey, engine_view: &mut EngineViewMut) -> WidgetFlags {
        let mut widget_flags = engine_view.store.purge_stroke(key);
        widget_flags |= self.current_pen.update_state(engine_view);
        widget_flags.redraw = true;
        widget_flags
    }

    /// Handle a requested animation frame.
    ///
    /// Can request another frame using `EngineViewMut#animation.claim_frame()`.
    pub fn handle_animation_frame(&mut self, engine_view: &mut EngineViewMut) {
        self.current_pen.handle_animation_frame(engine_view);
    }

    /// Insert text using the current pen, if possible.
    pub fn insert_text(
        &mut self,
        text: String,
        preferred_pos: Option<Vector2>,
        engine_view: &mut EngineViewMut,
    ) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if let Pen::Typewriter(t) = &mut self.current_pen {
            widget_flags |= t.insert_text(text, preferred_pos, engine_view);
        }

        // Report the current text input state.
        widget_flags.enable_text_input = Some(self.is_handling_text_input());

        widget_flags
    }

    /// Handle a pressed shortcut key.
    pub fn handle_pressed_shortcut_key(
        &mut self,
        shortcut_key: ShortcutKey,
        _now: Instant,
        engine_view: &mut EngineViewMut,
    ) -> (EventPropagation, WidgetFlags) {
        let mut widget_flags = WidgetFlags::default();
        let mut propagate = EventPropagation::Proceed;

        if let Some(action) = engine_view
            .config
            .pens_config
            .get_shortcut_action(shortcut_key)
        {
            match action {
                ShortcutAction::ChangePenStyle { style, mode } => match mode {
                    ShortcutMode::Temporary => {
                        widget_flags |= self.change_style_override(Some(style), engine_view);
                    }
                    ShortcutMode::Permanent => {
                        self.toggle_pen_style = None;
                        widget_flags |= self.change_style_int(style, engine_view);
                    }
                    ShortcutMode::Toggle => {
                        if let Some(toggle_pen_style) = self.toggle_pen_style {
                            // if the previous key was different, but also in toggle mode,
                            // we switch to the new style instead of toggling back
                            if self
                                .prev_shortcut_key
                                .map(|k| k != shortcut_key)
                                .unwrap_or(true)
                            {
                                widget_flags |= self.change_style_int(style, engine_view);
                            } else {
                                self.toggle_pen_style = None;
                                widget_flags |=
                                    self.change_style_int(toggle_pen_style, engine_view);
                            }
                        } else {
                            self.toggle_pen_style =
                                Some(self.current_pen_style(&engine_view.as_im()));
                            widget_flags |= self.change_style_int(style, engine_view);
                        }
                    }
                    ShortcutMode::Disabled => {}
                },
            }

            propagate = EventPropagation::Stop;
        }

        self.prev_shortcut_key = Some(shortcut_key);
        widget_flags.redraw = true;

        (propagate, widget_flags)
    }

    /// Fetch clipboard content from the current pen.
    #[allow(clippy::type_complexity)]
    pub fn fetch_clipboard_content(
        &self,
        engine_view: &EngineView,
    ) -> oneshot::Receiver<anyhow::Result<(Vec<(Vec<u8>, String)>, WidgetFlags)>> {
        self.current_pen.fetch_clipboard_content(engine_view)
    }

    /// Cut clipboard content from the current pen.
    #[allow(clippy::type_complexity)]
    pub fn cut_clipboard_content(
        &mut self,
        engine_view: &mut EngineViewMut,
    ) -> oneshot::Receiver<anyhow::Result<(Vec<(Vec<u8>, String)>, WidgetFlags)>> {
        self.current_pen.cut_clipboard_content(engine_view)
    }

    /// Internal method for changing the pen style, without some of the side effects that are happening in the public
    /// method.
    fn change_style_int(
        &mut self,
        new_style: PenStyle,
        engine_view: &mut EngineViewMut,
    ) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        if self.pen_mode_state.style(&engine_view.config.pens_config) != new_style {
            // Deselecting when changing the style
            let all_strokes = engine_view.store.selection_keys_as_rendered();
            engine_view.store.set_selected_keys(&all_strokes, false);

            self.pen_mode_state
                .set_style(&mut engine_view.config.pens_config, new_style);
            widget_flags |= self.reinstall_pen_current_style(engine_view);
            widget_flags.refresh_ui = true;
        }

        widget_flags
    }

    /// Handles the pen event in the global scope if the current pen has not handled it.
    ///
    /// Used to implement things like nudging the view, react to pressed buttons that weren't handled by th pen, ..
    fn handle_pen_event_global(
        &mut self,
        event: PenEvent,
        _now: Instant,
        engine_view: &mut EngineViewMut,
    ) -> (EventPropagation, WidgetFlags) {
        const MOVE_VIEW_FACTOR: f64 = 0.33;
        let mut widget_flags = WidgetFlags::default();

        let propagate = match event {
            PenEvent::Down { .. }
            | PenEvent::Up { .. }
            | PenEvent::Proximity { .. }
            | PenEvent::Text { .. }
            | PenEvent::Cancel => EventPropagation::Proceed,
            PenEvent::KeyPressed {
                keyboard_key,
                modifier_keys,
            } => match keyboard_key {
                KeyboardKey::NavUp => {
                    let nudge_amount = if modifier_keys.contains(&ModifierKey::KeyboardCtrl) {
                        engine_view.camera.size()[1]
                    } else {
                        engine_view.camera.size()[1] * MOVE_VIEW_FACTOR
                    };
                    widget_flags |= engine_view.camera.nudge_by(
                        nudge_amount,
                        NudgeDirection::North,
                        engine_view.document,
                    );
                    engine_view.store.regenerate_rendering_in_viewport_threaded(
                        engine_view.tasks_tx.clone(),
                        false,
                        engine_view.camera.viewport(),
                        engine_view.camera.image_scale(),
                    );

                    EventPropagation::Stop
                }
                KeyboardKey::NavDown => {
                    let nudge_amount = if modifier_keys.contains(&ModifierKey::KeyboardCtrl) {
                        engine_view.camera.size()[1]
                    } else {
                        engine_view.camera.size()[1] * MOVE_VIEW_FACTOR
                    };
                    widget_flags |= engine_view.camera.nudge_by(
                        nudge_amount,
                        NudgeDirection::South,
                        engine_view.document,
                    );
                    engine_view.store.regenerate_rendering_in_viewport_threaded(
                        engine_view.tasks_tx.clone(),
                        false,
                        engine_view.camera.viewport(),
                        engine_view.camera.image_scale(),
                    );

                    EventPropagation::Stop
                }
                KeyboardKey::NavLeft => {
                    let nudge_amount = if modifier_keys.contains(&ModifierKey::KeyboardCtrl) {
                        engine_view.camera.size()[0]
                    } else {
                        engine_view.camera.size()[0] * MOVE_VIEW_FACTOR
                    };
                    widget_flags |= engine_view.camera.nudge_by(
                        nudge_amount,
                        NudgeDirection::West,
                        engine_view.document,
                    );
                    engine_view.store.regenerate_rendering_in_viewport_threaded(
                        engine_view.tasks_tx.clone(),
                        false,
                        engine_view.camera.viewport(),
                        engine_view.camera.image_scale(),
                    );

                    EventPropagation::Stop
                }
                KeyboardKey::NavRight => {
                    let nudge_amount = if modifier_keys.contains(&ModifierKey::KeyboardCtrl) {
                        engine_view.camera.size()[0]
                    } else {
                        engine_view.camera.size()[0] * MOVE_VIEW_FACTOR
                    };
                    widget_flags |= engine_view.camera.nudge_by(
                        nudge_amount,
                        NudgeDirection::East,
                        engine_view.document,
                    );
                    engine_view.store.regenerate_rendering_in_viewport_threaded(
                        engine_view.tasks_tx.clone(),
                        false,
                        engine_view.camera.viewport(),
                        engine_view.camera.image_scale(),
                    );

                    EventPropagation::Stop
                }
                _ => EventPropagation::Proceed,
            },
        };

        (propagate, widget_flags)
    }

    fn handle_pen_progress(
        &mut self,
        progress: PenProgress,
        engine_view: &mut EngineViewMut,
    ) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();

        match progress {
            PenProgress::Idle => {}
            PenProgress::InProgress => {}
            PenProgress::Finished => {
                // take the style override when pen is finished
                if self.pen_mode_state.take_style_override().is_some() {
                    widget_flags.refresh_ui = true;
                    widget_flags |= self.reinstall_pen_current_style(engine_view);
                }
            }
        }

        self.progress = progress;

        widget_flags
    }

    fn handle_changed_pen_style(&mut self, engine_view: &mut EngineViewMut) -> WidgetFlags {
        let mut widget_flags = WidgetFlags::default();
        let current_style = self
            .pen_mode_state
            .current_style_w_override(&engine_view.config.pens_config);

        self.backlog_policy = match current_style {
            PenStyle::Brush => BacklogPolicy::Limit(Duration::from_millis(4)),
            PenStyle::Shaper => BacklogPolicy::Limit(Duration::from_millis(8)),
            PenStyle::Typewriter => BacklogPolicy::Limit(Duration::from_millis(33)),
            PenStyle::Eraser => BacklogPolicy::Limit(Duration::from_millis(33)),
            PenStyle::Selector => BacklogPolicy::Limit(Duration::from_millis(33)),
            PenStyle::Tools => BacklogPolicy::Disable,
        };

        // Report the current text input state.
        widget_flags.enable_text_input = Some(self.is_handling_text_input());
        widget_flags.redraw = true;

        widget_flags
    }
}

impl DrawableOnDoc for PenHolder {
    fn bounds_on_doc(&self, engine_view: &EngineView) -> Option<Aabb> {
        self.current_pen.bounds_on_doc(engine_view)
    }
    fn draw_on_doc(
        &self,
        cx: &mut rnote_compose::OverlayRecorder,
        engine_view: &EngineView,
    ) -> anyhow::Result<()> {
        cx.save().map_err(|e| anyhow::anyhow!("{e:?}"))?;

        self.current_pen.draw_on_doc(cx, engine_view)?;

        cx.restore().map_err(|e| anyhow::anyhow!("{e:?}"))?;
        Ok(())
    }
}

fn new_pen(pen_style: PenStyle) -> Pen {
    match pen_style {
        PenStyle::Brush => Pen::Brush(Brush::default()),
        PenStyle::Shaper => Pen::Shaper(Shaper::default()),
        PenStyle::Typewriter => Pen::Typewriter(Typewriter::default()),
        PenStyle::Eraser => Pen::Eraser(Eraser::default()),
        PenStyle::Selector => Pen::Selector(Selector::default()),
        PenStyle::Tools => Pen::Tools(Tools::default()),
    }
}
