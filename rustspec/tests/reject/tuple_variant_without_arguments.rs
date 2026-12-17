enum E {
    A,
    B(i32),
}

fn main() {
    let x: E = E::B;
    println!("{}", 1);
}
