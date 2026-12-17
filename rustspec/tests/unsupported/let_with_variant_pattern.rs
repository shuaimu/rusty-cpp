enum E {
    A(i32),
}

fn main() {
    let E::A(n) = E::A(1);
    println!("{}", n);
}
