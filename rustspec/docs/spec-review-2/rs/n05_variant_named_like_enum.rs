enum E { E(i32) }
fn main() { let x = E::E(3); match x { E::E(n) => println!("{}", n) } }
