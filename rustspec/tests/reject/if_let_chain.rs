enum E {
    A(i32),
    B,
}

fn main() {
    let e = E::A(1);
    let c = true;
    if let E::A(n) = e && c {
        println!("{}", n);
    }
}
