#![deny(unsafe_op_in_unsafe_fn)]

mod css;
#[cfg(feature = "host")]
mod host;
mod layout;
#[cfg(any(test, feature = "host"))]
mod palette;
#[cfg(any(test, feature = "host"))]
mod protocol;
mod store;

pub use store::{Appearance, Design, Profile, ROLES, Role, Theme, home};
pub type Result<T> = std::result::Result<T, String>;
