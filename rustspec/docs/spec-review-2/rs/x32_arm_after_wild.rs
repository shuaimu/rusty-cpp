enum E { A, B }
fn main() { let x = E::A; match x { _ => println!("{}", 1), E::B => println!("{}", 2) } }
