// `let x = if let Some(v) = e { v } else { return .. };` (rc.rs's and
// sync.rs's `Weak::drop`) run in both languages, with a ledger of every Clone
// and Drop. Through a `std::optional<std::remove_cvref_t<..>>` storage an
// `Option<&T>` payload was copied twice: each evaluation ran two Clone and two
// Drop calls that Rust never makes, and read a field of the twice-cloned
// object. The C++ output must print exactly what rustc's does.
//
// Over a place instead of a temporary (PLACE_SOURCE), the lowering's
// `unwrap()` would move the payload out of the place, where Rust borrows or
// copies it: that C++ must not compile.
use std::path::PathBuf;
use std::process::Command;

const SOURCE: &str = r#"
extern "C" {
    fn probe_note(kind: u32, id: u32);
}

pub fn note(kind: u32, id: u32) {
    unsafe { probe_note(kind, id) }
}

// kind 1 = Clone of id, 2 = Drop of id; no default constructor.
pub struct Tracked {
    pub id: u32,
}

impl Clone for Tracked {
    fn clone(&self) -> Self {
        note(1, self.id);
        Tracked { id: self.id + 1000 }
    }
}

impl Drop for Tracked {
    fn drop(&mut self) {
        note(2, self.id);
    }
}

pub struct Holder {
    pub t: Option<Tracked>,
}

impl Holder {
    pub fn get(&self) -> Option<&Tracked> {
        self.t.as_ref()
    }

    // An `Option<&Tracked>` payload: `t` is a reference.
    pub fn peek(&self) -> u32 {
        let t = if let Some(t) = self.get() { t } else { return 0 };
        t.id
    }

    // A by-value payload from a temporary Option (the shape of rc.rs's
    // `self.inner()`): `t` owns the value, dropped once at the end.
    pub fn make(&self) -> Option<Tracked> {
        if let Some(t) = &self.t { Some(Tracked { id: t.id + 1 }) } else { None }
    }

    pub fn take(&self) -> u32 {
        let t = if let Some(t) = self.make() { t } else { return 7 };
        note(3, t.id);
        t.id
    }
}

pub fn run() {
    let full = Holder { t: Some(Tracked { id: 9 }) };
    note(4, full.peek());
    note(4, full.peek());
    note(4, full.take());
    let empty = Holder { t: None };
    note(4, empty.peek());
    note(4, empty.take());
    note(0, 1);
    drop(full);
    note(0, 2);
}
"#;

// The same idiom over three places. Rust leaves each place holding its value
// (the first two bind `t: &mut Tracked` into it, the third copies a Copy `P`
// out of it); the lowering's non-const `unwrap()` would move the payload out
// and empty the place. The second scrutinee is a call, so no syntactic test
// in the transpiler can tell it from a temporary.
const PLACE_SOURCE: &str = r#"
extern "C" {
    fn probe_note(kind: u32, id: u32);
}

pub fn note(kind: u32, id: u32) {
    unsafe { probe_note(kind, id) }
}

pub struct Tracked {
    pub id: u32,
}

impl Clone for Tracked {
    fn clone(&self) -> Self {
        note(1, self.id);
        Tracked { id: self.id + 1000 }
    }
}

impl Drop for Tracked {
    fn drop(&mut self) {
        note(2, self.id);
    }
}

// An `&mut Option<T>` parameter.
pub fn bump(o: &mut Option<Tracked>) -> u32 {
    let t = if let Some(t) = o { t } else { return 0 };
    t.id += 1;
    t.id
}

pub struct H {
    pub t: Option<Tracked>,
}

impl H {
    pub fn slot(&mut self) -> &mut Option<Tracked> {
        &mut self.t
    }

    // A method returning `&mut Option<T>`.
    pub fn bump(&mut self) -> u32 {
        let t = if let Some(t) = self.slot() { t } else { return 0 };
        t.id += 1;
        t.id
    }
}

// A Copy payload, not trivially copyable in C++, in a field.
#[derive(Clone, Copy)]
pub struct P {
    pub a: Option<u32>,
    pub b: u32,
}

pub struct Q {
    pub p: Option<P>,
}

impl Q {
    pub fn read(&mut self) -> u32 {
        let p = if let Some(p) = self.p { p } else { return 0 };
        p.b + p.a.unwrap_or(0)
    }
}

pub fn run() {
    let mut o = Some(Tracked { id: 20 });
    note(4, bump(&mut o));
    note(4, bump(&mut o));
    note(5, o.as_ref().map(|t| t.id).unwrap_or(77));
    drop(o);
    let mut h = H { t: Some(Tracked { id: 60 }) };
    note(4, h.bump());
    note(4, h.bump());
    note(5, if h.t.is_some() { 1 } else { 0 });
    drop(h);
    let mut q = Q { p: Some(P { a: Some(5), b: 10 }) };
    note(4, q.read());
    note(4, q.read());
    note(5, if q.p.is_some() { 1 } else { 0 });
}
"#;

fn checked(command: &mut Command) -> String {
    let output = command.output().expect("run fixture command");
    assert!(
        output.status.success(),
        "{command:?}\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8_lossy(&output.stdout).into_owned()
}

#[test]
fn if_let_value_with_a_return_else_matches_rustc_clone_and_drop_ledger() {
    let scratch = tempfile::tempdir().unwrap();
    let rust = scratch.path().join("ledger.rs");
    let rust_main = scratch.path().join("rust_main.rs");
    let rust_exe = scratch.path().join("rust_run");
    std::fs::write(&rust, SOURCE).unwrap();
    std::fs::write(
        &rust_main,
        format!(
            "#[allow(dead_code)]\nmod fixture {{\n{SOURCE}\n}}\n#[no_mangle]\npub extern \"C\" fn probe_note(kind: u32, id: u32) {{ println!(\"{{}} {{}}\", kind, id); }}\nfn main() {{ fixture::run(); }}\n"
        ),
    )
    .unwrap();
    checked(
        Command::new("rustc")
            .args(["--edition=2021", "-O"])
            .arg(&rust_main)
            .arg("-o")
            .arg(&rust_exe),
    );
    let expected = checked(&mut Command::new(&rust_exe));
    // rustc's own ledger: no Clone at all, and each Tracked dropped once.
    assert!(!expected.lines().any(|l| l.starts_with("1 ")), "{expected}");
    assert_eq!(expected, "4 9\n4 9\n3 10\n2 10\n4 10\n4 0\n4 7\n0 1\n2 9\n0 2\n");

    let module = scratch.path().join("ledger.cppm");
    checked(
        Command::new(env!("CARGO_BIN_EXE_rusty-cpp-transpiler"))
            .arg(&rust)
            .arg("-o")
            .arg(&module)
            .args(["-m", "if_let_ledger"]),
    );
    let cpp = std::fs::read_to_string(&module).unwrap();
    assert!(!cpp.contains("_iflet_value"), "no value storage:\n{cpp}");

    let clang = std::env::var("CXX").unwrap_or_else(|_| "clang++".into());
    let include = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../include");
    let pcm = scratch.path().join("ledger.pcm");
    let object = scratch.path().join("ledger.o");
    let importer = scratch.path().join("importer.cpp");
    let executable = scratch.path().join("cpp_run");
    let flags = ["-std=c++23", "-O2", "-DRUSTY_PORTABLE_INTRINSICS=1"];
    std::fs::write(
        &importer,
        r#"
#include <cstdint>
#include <cstdio>
import if_let_ledger;
extern "C" void probe_note(uint32_t kind, uint32_t id) {
    std::printf("%u %u\n", kind, id);
}
int main() {
    run();
    return 0;
}
"#,
    )
    .unwrap();
    checked(
        Command::new(&clang)
            .args(flags)
            .arg("-I")
            .arg(&include)
            .arg("--precompile")
            .arg(&module)
            .arg("-o")
            .arg(&pcm),
    );
    checked(
        Command::new(&clang)
            .args(flags)
            .arg("-c")
            .arg(&pcm)
            .arg("-o")
            .arg(&object),
    );
    checked(
        Command::new(&clang)
            .args(flags)
            .arg("-I")
            .arg(&include)
            .arg(format!("-fmodule-file=if_let_ledger={}", pcm.display()))
            .arg(&importer)
            .arg(&object)
            .arg("-o")
            .arg(&executable),
    );
    let actual = checked(&mut Command::new(executable));
    assert_eq!(actual, expected, "C++ ledger differs from rustc's");
}

#[test]
fn if_let_value_with_a_return_else_over_a_place_does_not_compile() {
    let scratch = tempfile::tempdir().unwrap();
    let rust = scratch.path().join("place.rs");
    let rust_main = scratch.path().join("rust_main.rs");
    let rust_exe = scratch.path().join("rust_run");
    std::fs::write(&rust, PLACE_SOURCE).unwrap();
    std::fs::write(
        &rust_main,
        format!(
            "#[allow(dead_code)]\nmod fixture {{\n{PLACE_SOURCE}\n}}\n#[no_mangle]\npub extern \"C\" fn probe_note(kind: u32, id: u32) {{ println!(\"{{}} {{}}\", kind, id); }}\nfn main() {{ fixture::run(); }}\n"
        ),
    )
    .unwrap();
    checked(
        Command::new("rustc")
            .args(["--edition=2021", "-O"])
            .arg(&rust_main)
            .arg("-o")
            .arg(&rust_exe),
    );
    // rustc's ledger: every place still holds its value after both calls.
    assert_eq!(
        checked(&mut Command::new(&rust_exe)),
        "4 21\n4 22\n5 22\n2 22\n4 61\n4 62\n5 1\n2 62\n4 15\n4 15\n5 1\n"
    );

    let module = scratch.path().join("place.cppm");
    checked(
        Command::new(env!("CARGO_BIN_EXE_rusty-cpp-transpiler"))
            .arg(&rust)
            .arg("-o")
            .arg(&module)
            .args(["-m", "if_let_place"]),
    );
    let cpp = std::fs::read_to_string(&module).unwrap();
    assert_eq!(cpp.matches("auto&& _iflet_scrutinee").count(), 3, "{cpp}");

    let clang = std::env::var("CXX").unwrap_or_else(|_| "clang++".into());
    let include = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../include");
    let output = Command::new(&clang)
        .args(["-std=c++23", "-O2", "-DRUSTY_PORTABLE_INTRINSICS=1", "-ferror-limit=0"])
        .arg("-I")
        .arg(&include)
        .arg("--precompile")
        .arg(&module)
        .arg("-o")
        .arg(scratch.path().join("place.pcm"))
        .output()
        .expect("run clang");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!output.status.success(), "the place scrutinees compiled:\n{cpp}");
    // Exactly the three guards, and no other error.
    let errors: Vec<&str> = stderr.lines().filter(|l| l.contains("error:")).collect();
    assert_eq!(errors.len(), 3, "{stderr}");
    for error in errors {
        assert!(
            error.contains("error: static assertion failed")
                && error.contains("is lowered only when e is a temporary"),
            "{stderr}"
        );
    }
}
