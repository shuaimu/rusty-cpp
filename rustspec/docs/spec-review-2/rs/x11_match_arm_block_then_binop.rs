enum E { A, B }
fn main() { let x = E::A; let y = match x { E::A => { 1 } E::B => 2 }; println!("{}", y); }
