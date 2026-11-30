// A vendored reference-counting port must keep every path that frees its
// inner block. The port's post_transpile_patch.py holds the requirements
// (check_drop_paths: the decrement, the `== 0` test, deallocation through
// the stored allocator, no default-constructed allocator, the order of
// drop_slow); this test runs that check, read-only, over the COMMITTED
// transpiled/<port>/ files, so a hand edit or a re-vendoring that loses one
// fails `cargo test` (gate.sh runs it), not only a manual
// docs/port_regen/regen_diff.sh run. (The 1feb432b re-vendoring lost
// rc_port's ~Weak deallocation, and every Rc leaked its block, with the
// whole suite green.)
use std::path::PathBuf;
use std::process::Command;

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("transpiler/ has a parent")
        .to_path_buf()
}

fn check_port(port: &str) {
    let root = repo_root();
    let patcher = root.join("docs").join(port).join("post_transpile_patch.py");
    let vendored = root.join("transpiled").join(port);
    let out = Command::new("python3")
        .arg(&patcher)
        .arg("--check-drop-paths")
        .arg(&vendored)
        .output()
        .unwrap_or_else(|e| panic!("running python3 {}: {e}", patcher.display()));
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success(),
        "{port}: drop-path check failed ({}):\n{stdout}{stderr}",
        out.status
    );
    assert!(
        stdout.contains("drop paths checked:"),
        "{port}: the check did not report what it checked:\n{stdout}{stderr}"
    );
}

#[test]
fn rc_port_keeps_its_block_freeing_paths() {
    check_port("rc_port");
}

#[test]
fn arc_port_keeps_its_block_freeing_paths() {
    check_port("arc_port");
}
