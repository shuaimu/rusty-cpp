enum E {
    A(i32, i32),
    B,
}

fn main() {
    let e = E::A(1, 2);
    match e {
        E::A(x, x) => println!("{}", x),
        E::B => {}
    }
}
