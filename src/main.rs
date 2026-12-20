//! quantikz-render: the circuit renderer of quantikz-preview.nvim. One
//! long-lived process per Neovim: one JSON request per line on stdin and one
//! reply per line on stdout. Labels are typeset by RaTeX with the KaTeX fonts
//! built in, so there is no TeX run and nothing else to install.
//!
//! By hand:  quantikz-render --once request.json

mod canvas;
mod label;
mod render;

use serde_json::{json, Value};
use std::io::{BufRead, Write};
use std::time::Instant;

/// Bumped when requests or replies change shape; the Lua side checks it.
const PROTOCOL: u32 = 1;

fn handle(r: &mut render::Renderer, line: &str) -> Value {
    let req: Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(e) => return json!({"error": format!("bad request: {e}"), "id": null}),
    };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| r.handle(&req)));
    let mut resp = match result {
        Ok(Ok(v)) => v,
        Ok(Err(e)) => json!({ "error": e }),
        Err(_) => json!({"error": "the renderer failed on this circuit (see :Quantikz status)"}),
    };
    resp["id"] = req.get("id").cloned().unwrap_or(Value::Null);
    resp
}

fn emit(v: &Value) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{v}");
    let _ = out.flush();
}

fn serve() {
    let t0 = Instant::now();
    let mut r = render::Renderer::default();
    r.warmup();
    emit(&json!({
        "ready": true,
        "ms": t0.elapsed().as_millis() as u64,
        "version": env!("CARGO_PKG_VERSION"),
        "protocol": PROTOCOL,
    }));
    for line in std::io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        let line = line.trim();
        if !line.is_empty() {
            emit(&handle(&mut r, line));
        }
    }
}

fn main() {
    // one line per panic: Neovim keeps the renderer's last stderr lines
    std::panic::set_hook(Box::new(|info| eprintln!("quantikz-render: {info}")));
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("--version") => println!("quantikz-render {} (protocol {PROTOCOL})", env!("CARGO_PKG_VERSION")),
        Some("--once") => {
            let Some(path) = args.get(2) else {
                eprintln!("usage: quantikz-render --once request.json");
                std::process::exit(2);
            };
            let line = std::fs::read_to_string(path).unwrap_or_else(|e| {
                eprintln!("{path}: {e}");
                std::process::exit(1);
            });
            println!("{}", handle(&mut render::Renderer::default(), &line.replace('\n', " ")));
        }
        _ => serve(),
    }
}
