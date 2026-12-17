enum E { A, V(i32) }
fn main() { let x = E::V(4); match x { E::V(A) => println!("{}", A), E::A => {} } }
