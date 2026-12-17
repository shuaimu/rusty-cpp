struct S {
    a: i32,
}

fn make() -> S {
    S { a: 1 }
}

fn main() {
    println!("{}", make().a);
}
