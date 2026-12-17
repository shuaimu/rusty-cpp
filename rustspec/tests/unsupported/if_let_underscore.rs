enum E {
    A,
    B(i32),
}

fn main() {
    let e = E::B(3);
    if let _ = e {
        println!("{}", 1);
    } else {
        println!("{}", 2);
    }
}
