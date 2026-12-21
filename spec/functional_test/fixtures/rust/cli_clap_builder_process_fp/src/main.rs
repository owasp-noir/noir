use clap::Arg;
use std::process::Command;

fn main() {
    let _ = Command::new("git").arg("status");
    let _ = Arg::new("revision");
}
