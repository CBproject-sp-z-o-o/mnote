// Imports
use rnote_compose::eventresult::EventPropagation;

pub trait EventPropagationExt {
    fn into_glib(self) -> glib::Propagation;
    fn from_glib(value: glib::Propagation) -> Self;
}

impl EventPropagationExt for EventPropagation {
    fn into_glib(self) -> glib::Propagation {
        match self {
            EventPropagation::Proceed => glib::Propagation::Proceed,
            EventPropagation::Stop => glib::Propagation::Stop,
        }
    }

    fn from_glib(value: glib::Propagation) -> Self {
        match value {
            glib::Propagation::Stop => Self::Stop,
            glib::Propagation::Proceed => Self::Proceed,
        }
    }
}
