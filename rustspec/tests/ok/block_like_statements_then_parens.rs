enum E { A, B }
fn main() {
    let e = E::A;
    let k = 3;
    match e { E::A => {} E::B => {} }
    (k);
    for i in 0..2 { println!("{}", i); }
    -k;
    println!("{}", k);
}
