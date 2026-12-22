use opencode_service::delegate;
use opencode_util::error;

use super::Context;
use crate::args::ColabArgs;

/// The TypeScript command owns the `OpenTunnel` SDK, which the notebook's secret needs.
pub fn run(_context: &Context, _args: &ColabArgs) -> error::Result<()> {
    // The TypeScript binary replaces this process, so this process's queued records go first.
    crate::telemetry::flush();
    Err(delegate::forward().into())
}
