struct S {
    a: i32,
}

fn main() {
    let s = S { a: 1 };
    match s {
        S { a } => println!("{}", a),
    }
}
