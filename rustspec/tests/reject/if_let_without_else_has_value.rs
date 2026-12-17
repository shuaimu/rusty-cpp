enum E {
    A(i32),
    B,
}

fn main() {
    let e = E::A(1);
    let x: i32 = if let E::A(n) = e { n };
}
