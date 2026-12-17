enum E {
    A,
    B,
}

fn main() {
    let x = 1;
    match x {
        E::A => println!("{}", 1),
        _ => println!("{}", 2),
    }
}
