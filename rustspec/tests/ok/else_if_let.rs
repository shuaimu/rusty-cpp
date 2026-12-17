enum E {
    A,
    B,
}

fn main() {
    let e = E::A;
    if let E::A = e {
        println!("{}", 1);
    } else if let E::B = e {
        println!("{}", 2);
    } else {
        println!("{}", 3);
    }
}
