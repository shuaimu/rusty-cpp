enum E {
    A,
    B,
}

fn main() {
    let e = E::A;
    let x = match e {
        E::A => 1,
        E::B => true,
    };
}
