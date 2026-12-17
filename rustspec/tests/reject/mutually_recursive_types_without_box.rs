struct S {
    e: E,
}

enum E {
    A(S),
    B,
}

fn main() {
    println!("{}", 1);
}
