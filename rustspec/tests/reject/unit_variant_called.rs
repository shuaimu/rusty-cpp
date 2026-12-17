enum E {
    A,
    B(i32),
}

fn main() {
    let e = E::A();
    println!("{}", 1);
}
