enum E { A, B }
fn main() { let x = E::A; match x { E::A => println!("{}", 1), E::A => println!("{}", 2), E::B => {} } }
