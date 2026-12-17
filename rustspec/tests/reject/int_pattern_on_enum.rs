enum E {
    A,
    B,
}

fn main() {
    let e = E::A;
    match e {
        0 => println!("{}", 1),
        _ => println!("{}", 2),
    }
}
