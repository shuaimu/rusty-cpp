enum E {
    A(i32),
    B,
}

fn main() {
    let e = E::A(1);
    let E::A(n) = e else {
        return;
    };
    println!("{}", n);
}
