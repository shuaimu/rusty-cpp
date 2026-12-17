enum E {
    A,
    B(i32),
}

fn main() {
    let e = E::B(1);
    match e {
        E::A => println!("{}", 1),
    }
}
