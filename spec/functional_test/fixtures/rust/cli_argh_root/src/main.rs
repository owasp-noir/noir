use argh::FromArgs;

#[derive(FromArgs)]
/// A small CLI.
struct Cli {
    /// show extra details
    #[argh(switch, short = 'v')]
    verbose: bool,
}

fn main() {}
