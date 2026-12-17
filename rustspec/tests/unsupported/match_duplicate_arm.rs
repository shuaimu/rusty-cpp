enum E {
    A,
    B,
}

fn main() {
    let e = E::A;
    match e {
        E::A => println!("{}", 1),
        E::A => println!("{}", 2),
        E::B => println!("{}", 3),
    }
}
