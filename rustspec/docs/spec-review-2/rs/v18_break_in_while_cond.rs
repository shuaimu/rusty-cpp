fn main() { let mut n = 0; loop { while (if n > 2 { break } else { true }) { n += 1; } } println!("{}", n); }
