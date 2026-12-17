enum E {
    A,
    B,
}

enum F {
    A,
    B,
}

fn main() {
    let e = E::A;
    match e {
        F::A => println!("{}", 1),
        E::B => println!("{}", 2),
    }
}
