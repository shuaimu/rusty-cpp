enum E { A(i32) }
fn main() { let x = E::A(4); if let E::A(n) = x { println!("{}", n); } else { println!("{}", 0); } }
