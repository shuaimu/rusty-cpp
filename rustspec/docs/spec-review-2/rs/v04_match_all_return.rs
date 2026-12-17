enum E { A, B }
fn f(x: E) -> i32 { match x { E::A => return 1, E::B => return 2 } }
fn main() { println!("{}", f(E::A)); println!("{}", f(E::B)); }
