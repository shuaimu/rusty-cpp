enum E {
    A,
    B(i32),
}

fn main() {
    let e = E::A;
    match e {
        E::A() => println!("{}", 1),
        E::B(n) => println!("{}", n),
    }
}
