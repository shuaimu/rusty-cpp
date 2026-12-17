struct S {
    a: i32,
    b: i32,
}

fn main() {
    let s = S { a: 1, b: 2 };
    let t = S { a: 3, ..s };
    println!("{}", t.b);
}
