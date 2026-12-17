enum E { A, B }
fn main() { let mut n = 0; loop { n += 1; if let E::A = (if n > 2 { break } else { E::A }) { println!("{}", n); } } println!("{}", 0); }
