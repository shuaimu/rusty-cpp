enum E { A, B }
fn main() { let mut n = 0; loop { while let E::A = (if n > 2 { break } else { E::A }) { n += 1; } } }
