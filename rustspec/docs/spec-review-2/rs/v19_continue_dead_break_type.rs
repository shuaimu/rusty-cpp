fn f() -> i32 { let mut n = 0; loop { n += 1; if n > 3 { return n; } continue; break; } }
fn main() { println!("{}", f()); }
