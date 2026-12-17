enum E { V(i32), W }
fn main() { let x = E::V(1); match x { E::V(n) => match x { E::V(m) => println!("{}", n + m), E::W => {} }, E::W => {} } }
