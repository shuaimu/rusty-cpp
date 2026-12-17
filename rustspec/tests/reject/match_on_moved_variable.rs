enum E {
    A,
    B,
}

fn main() {
    let e = E::A;
    let f = e;
    match e {
        E::A => println!("{}", 1),
        E::B => println!("{}", 2),
    }
}
