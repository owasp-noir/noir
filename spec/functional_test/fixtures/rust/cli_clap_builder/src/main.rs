use clap::{Arg, ArgAction, Command};

fn command() -> Command {
    Command::new("display-name-is-not-the-binary-name")
        .arg(Arg::new("config").short('c').long("config").value_name("FILE"))
        .arg(Arg::new("source"))
        .arg(Arg::new("token").env("API_TOKEN"))
        .arg(Arg::new("verbose").short('v').action(ArgAction::SetTrue))
        .subcommand(
            Command::new("serve")
                .arg(Arg::new("port").short('p').long("port"))
                .subcommand(Command::new("status")),
        )
}

fn main() {
    let _ = command().get_matches();
}
