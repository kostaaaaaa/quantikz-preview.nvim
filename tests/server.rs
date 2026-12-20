//! The line protocol, through the real binary.
use std::io::{BufRead, BufReader, Write};
use std::process::{Command, Stdio};

#[test]
fn server_protocol() {
    let mut p = Command::new(env!("CARGO_BIN_EXE_quantikz-render"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = p.stdin.take().unwrap();
    let mut out = BufReader::new(p.stdout.take().unwrap());
    let mut line = String::new();
    let mut next = |line: &mut String| -> serde_json::Value {
        line.clear();
        out.read_line(line).unwrap();
        serde_json::from_str(line).unwrap()
    };

    let ready = next(&mut line);
    assert_eq!(ready["ready"], true, "{ready}");
    assert_eq!(ready["protocol"], 1, "{ready}");

    writeln!(stdin, "this is not json").unwrap();
    let bad = next(&mut line);
    assert!(bad["error"].is_string(), "{bad}");

    let png = std::env::temp_dir().join(format!("quantikz-server-test-{}.png", std::process::id()));
    let req = serde_json::json!({
        "id": 42,
        "circuit": {"nrows": 1, "ncols": 2, "rows": [{"len": 2, "segs": ["", "q"]}],
                    "nodes": [{"id": 1, "r": 1, "c": 2, "k": "gate", "label": "H"}]},
        "opts": {"out": png.to_string_lossy()},
    });
    writeln!(stdin, "{req}").unwrap();
    let ok = next(&mut line);
    assert_eq!(ok["id"], 42, "{ok}");
    assert!(ok["path"].is_string(), "{ok}");

    drop(stdin);
    assert!(p.wait().unwrap().success());
    let _ = std::fs::remove_file(png);
}
