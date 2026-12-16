struct S {
    a: i32,
}

fn main() {
    let s = S { a: 1, a: 2 };
    println!("{}", s.a);
}
