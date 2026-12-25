use rwf::prelude::*;

fn routes() {
    let _routes = vec![
        route!(r#"/raw"# => IndexController),
        route!("/ite\x6ds" => IndexController),
    ];
}
