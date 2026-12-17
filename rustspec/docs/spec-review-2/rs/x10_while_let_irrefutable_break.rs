enum E { A(i32) }
fn main() { let mut n = 0; while let E::A(k) = E::A(n) { n += 1; if k > 2 { break; } } println!("{}", n); }
