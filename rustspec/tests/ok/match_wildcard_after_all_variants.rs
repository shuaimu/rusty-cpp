enum E {
    A,
    B,
}

fn main() {
    let e = E::A;
    match e {
        E::A => println!("{}", 1),
        E::B => println!("{}", 2),
        _ => println!("{}", 3),
    }
}
