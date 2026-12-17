enum E {
    A(i32),
    B,
}

fn main() {
    let e = E::A(1);
    match e {
        E::A(x) => {
            x = 2;
        }
        E::B => {}
    }
}
