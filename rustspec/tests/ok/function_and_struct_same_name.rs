struct S {
    a: i32,
}

fn S() -> i32 {
    3
}

// A struct and a function may share a name (different namespaces).
fn main() {
    let s = S { a: 1 };
    println!("{}", S() + s.a);
}
