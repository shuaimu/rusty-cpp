enum E {
    A(i32),
    B,
}

fn main() {
    let x = 5;
    let e = E::A(9);
    match e {
        E::A(x) => println!("{}", x),
        E::B => println!("{}", x),
    }
    println!("{}", x);
}
