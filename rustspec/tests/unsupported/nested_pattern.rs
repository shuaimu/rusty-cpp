enum F {
    C(i32),
    D,
}

enum E {
    A(F),
    B,
}

fn main() {
    let e = E::A(F::C(4));
    match e {
        E::A(F::C(n)) => println!("{}", n),
        _ => println!("{}", 0),
    }
}
