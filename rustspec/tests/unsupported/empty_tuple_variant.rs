enum E {
    A,
    B(),
}

fn main() {
    let x = E::B();
    match x {
        E::B() => println!("{}", 1),
        E::A => println!("{}", 2),
    }
}
