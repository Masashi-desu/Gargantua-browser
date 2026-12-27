//! Decisions with no dependency on an engine, transport, database, clock or OS.
#![forbid(unsafe_code)]

mod policy;
mod routing;
mod sync;
mod tabs;
pub use policy::*;
pub use routing::*;
pub use sync::shareable_url;
pub use tabs::*;
