use clap::{Args, Parser, Subcommand};

#[derive(Parser)]
struct Cli {
    #[arg(long)]
    root_only: bool,
    #[command(flatten)]
    shared: SharedArgs,
    #[command(subcommand)]
    command: Commands,
}

#[derive(Args)]
struct SharedArgs {
    #[arg(long, env = "SHARED_TOKEN")]
    token: String,
}

#[derive(Subcommand)]
enum Commands {
    Users(UsersArgs),
    Build(BuildArgs),
}

#[derive(Args)]
struct UsersArgs {
    #[arg(long)]
    user_id: String,
    #[command(flatten)]
    common: CommonArgs,
}

#[derive(Args)]
struct BuildArgs {
    #[arg(long)]
    release: bool,
    #[command(flatten)]
    common: CommonArgs,
}

#[derive(Args)]
struct CommonArgs {
    #[arg(long, env = "COMMON_FORMAT")]
    format: String,
}

// This type is never flattened into the Parser or a subcommand.
#[derive(Args)]
struct OrphanArgs {
    #[arg(long)]
    ghost: bool,
}

fn main() {
    let _cli = Cli::parse();
}
