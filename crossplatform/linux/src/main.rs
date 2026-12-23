use std::io::Write;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let out = tell_core::cli::run(&args, &tell_linux::ctx());
    let _ = std::io::stdout().write_all(out.stdout.as_bytes());
    let _ = std::io::stderr().write_all(out.stderr.as_bytes());
    std::process::exit(out.code);
}
