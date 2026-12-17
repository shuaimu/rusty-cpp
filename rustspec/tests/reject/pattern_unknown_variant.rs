enum E {
    A,
    B,
}

fn main() {
    let e = E::A;
    match e {
        E::A => println!("{}", 1),
        E::C => println!("{}", 2),
    }
}
