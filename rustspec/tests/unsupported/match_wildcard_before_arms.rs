enum E {
    A,
    B,
}

fn main() {
    let e = E::A;
    match e {
        _ => println!("{}", 1),
        E::B => println!("{}", 2),
    }
}
