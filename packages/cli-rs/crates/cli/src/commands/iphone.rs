#[cfg(target_os = "macos")]
mod usb;

use opencode_util::error;

pub fn run() -> error::Result<()> {
    match report() {
        Ok(report) => crate::output::print(&opencode_tui_ui::terminal_text(&report)),
        Err(message) => {
            eprintln!("{}", opencode_tui_ui::terminal_text(&message));
            Err(crate::output::Exit(1).into())
        }
    }
}

#[cfg(target_os = "macos")]
fn report() -> Result<String, String> {
    usb::status(std::path::Path::new(usb::SOCKET)).map(|status| status.report())
}

#[cfg(not(target_os = "macos"))]
fn report() -> Result<String, String> {
    Err("opencode iphone needs a Mac.".to_owned())
}
