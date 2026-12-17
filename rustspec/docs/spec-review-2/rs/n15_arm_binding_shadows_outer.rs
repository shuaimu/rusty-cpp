enum E { V(i32) }
fn main() { let n = 1; let x = E::V(4); match x { E::V(n) => println!("{}", n) } println!("{}", n); }
